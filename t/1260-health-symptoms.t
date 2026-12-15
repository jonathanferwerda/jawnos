# tests-for: lib/JawnOS/Domain/HealthVocabulary.pm lib/JawnOS/Domain/HealthSymptom.pm lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/HealthLogic.pm lib/JawnOS/Controller/manager_health_app.pm
# covers:    The qualified symptom shelf. Every body part offers the descriptors
#            that fit it; every descriptor maps to a real kind; the everyday
#            examples resolve their symptom, side, pattern, onset, trend,
#            evidence, certainty, care and treatment; the richer observation
#            survives the clean and the writer; the check-in questions come
#            from the record and the derivation; and one answer refreshes,
#            lowers or clears the row it asks about. No model, no live database.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Domain/HealthVocabulary.pm";
require "$root/lib/JawnOS/Domain/HealthSymptom.pm";
require "$root/lib/JawnOS/Domain/HealthLogic.pm";
require "$root/lib/JawnOS/Controller/manager_health_app.pm";

package FakeQuery;
sub hashes { return [] }
package main;

package SymptomController;
sub new { my ($class, %p) = @_; return bless { params => { %p }, json => undef }, $class }
sub param { return $_[0]{'params'}{$_[1]} }
sub render { $_[0]{'json'} = $_[1]{'json'} if exists $_[1]{'json'}; return $_[0] }
package main;

local *subs::format_name = sub {
	my ($w) = @_;
	$w = '' unless defined $w;
	$w =~ s/_/ /g;
	$w =~ s/\b(\w)/\U$1/g;
	return $w;
};
local *subs::ui = sub { return $_[0] // '' };
local *subs::rightNow = sub { return 1_764_000_000_000 };
local *subs::random_string_creator = sub { return 'r' x ($_[0] || 11) };
local *subs::unformat_name = sub {
	my $s = lc($_[0] // '');
	$s =~ s/[^a-z0-9]+/_/g;
	$s =~ s/^_+|_+$//g;
	return $s;
};
local *subs::health_person_app = sub { return ($_[0] // '') eq 'jon_ferwerda' ? 'jon_ferwerda' : '' };
local *subs::health_subject = sub { return 'jon_ferwerda' };
local *subs::db_query = sub { return bless {}, 'FakeQuery' };
local *subs::setting_setter = sub { return 1 };
local *subs::setting_grabber = sub { return '' };
local *Manager::appointment_writer = sub { return { uuid => 'feel-shelf' } };

# ---------------------------------------------------------------- the shelf
my @zones = sort keys %{ subs::health_zone_names() };
my $valid_kind = subs::health_kind_names();
my $bad_kind = 0;
for my $zone (@zones) {
	my $rows = subs::health_symptom_candidates($zone, '');
	ok(ref $rows eq 'ARRAY' && @{$rows} >= 5, "$zone offers a symptom shelf");
	for my $row (@{$rows}) {
		$bad_kind++ unless $valid_kind->{ $row->{'kind'} // '' };
	}
}
is($bad_kind, 0, 'every descriptor glows as a real kind');

my %back = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('upper_back', '') };
ok($back{'itchy'}, 'an upper back offers itchy');
ok($back{'rash'}, 'and a rash');
ok($back{'sore'}, 'and sore');
ok($back{'mole'}, 'and a mole');

my %ear = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('ear_left', '') };
ok($ear{'popping'}, 'an ear offers popping');
ok($ear{'ringing'}, 'and ringing');
ok($ear{'blocked'}, 'and blocked');
ok($ear{'pressure'}, 'and pressure');
ok($ear{'dizzy'}, 'and dizziness');
ok($ear{'hearing_loss'}, 'and muffled hearing');

my %eardrum = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('ear_left', 'eardrum') };
ok($eardrum{'discharge'} && $eardrum{'sore'}, 'an eardrum offers discharge and soreness');
my %canals = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('ear_left', 'semicircular_canals') };
ok($canals{'dizzy'} && $canals{'ringing'}, 'the semicircular canals offer dizziness and ringing');
my %sinus = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('face', 'maxillary_sinus_left') };
ok($sinus{'sinus_pressure'} && $sinus{'blocked'} && $sinus{'smell_loss'} && $sinus{'facial_pain'},
	'a maxillary sinus offers sinus pressure, blockage, lost smell and facial pain');
my %bladder = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('pelvis', 'bladder') };
ok($bladder{'urination_pain'} && $bladder{'urination_frequent'} && $bladder{'urination_urgency'}
	&& $bladder{'blood_in_urine'}, 'the bladder shelf offers all four urinary descriptors');
my %kidney = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('lower_back', 'kidney_left') };
ok($kidney{'urination_pain'} && $kidney{'urination_frequent'} && $kidney{'urination_urgency'}
	&& $kidney{'blood_in_urine'} && $kidney{'fever'}, 'the kidney shelf offers the urinary descriptors and fever');
is(subs::health_symptom_lookup('facial tenderness')->[0]{'symptom'}, 'facial_pain',
	'facial tenderness is the facial pain descriptor');

my %tongue = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('jaw', 'tongue') };
ok($tongue{'stinging'}, 'a tongue offers stinging');
ok($tongue{'taste_loss'}, 'and lost taste');

my %heart = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'heart') };
ok($heart{'palpitations'}, 'a heart offers palpitations');
ok($heart{'breathless'}, 'and breathlessness');
my %tricuspid = map { $_->{'id'} => 1 } @{ subs::health_symptom_candidates('chest', 'tricuspid_valve') };
ok($tricuspid{'palpitations'} && $tricuspid{'swollen'}, 'a tricuspid valve offers palpitations and swelling');

# The close-up reads the words into independent clauses and keeps each side.
my $hands = subs::health_symptom_readings(
	'My right hand has pretty bad eczema on the back side, with some rashing. '
	. 'My left hand just has one small dot of eczema at the base of my hand near the wrist'
);
is(scalar @{$hands}, 2, 'a two-hand sentence is two readings');
is($hands->[0]{'zone'}, 'hand_right', 'the first reading is the right hand');
is($hands->[1]{'zone'}, 'hand_left', 'the second is the left hand');
ok(grep { $_ eq 'eczema' || $_ eq 'rash' } @{ $hands->[0]{'symptoms'} }, 'the eczema/rash descriptor is kept');

# ---------------------------------------------------------------- the words
my $ear_mods = subs::health_symptom_modifiers(
	'My ear has this popping sensation every couple of minutes and when I swallow');
is($ear_mods->{'pattern'}, 'intermittent', 'every couple of minutes is intermittent');
is($ear_mods->{'evidence'}, 'sensation', 'a popping sensation is felt, not seen');

my $cream = subs::health_symptom_modifiers(
	'I put on anzupgo cream yesterday, and the eczema on my right hand is a lot better, not totally clear');
is($cream->{'trend'}, 'better', 'a lot better is a better trend');
like($cream->{'treatment'}, qr/anzupgo/, 'the cream is kept');
is($cream->{'treatment_response'}, 'better', 'and its response');

my $mole = subs::health_symptom_modifiers(
	'I think I have a mole on my back that I should get checked out');
is($mole->{'certainty'}, 'hedged', 'I think is hedged');
is($mole->{'care'}, 'check', 'should get it checked is care');
is($mole->{'evidence'}, 'worry', 'a concern with no sign is a worry');

my $crotch = subs::health_vocabulary_lookup('my crotch got itchy about 20 minutes ago it\'s better now');
is($crotch->{'symptoms'}[0]{'symptom'}, 'itchy', 'the itch is the symptom');
is($crotch->{'zones'}[0]{'zone'}, 'pelvis', 'crotch reaches the pelvis');
is($crotch->{'modifiers'}{'onset'}, 'now', '20 minutes ago is just now');
is($crotch->{'modifiers'}{'trend'}, 'better', 'and it is better now');

my $prompt = subs::health_vocabulary_prompt('my tongue stings and I can\'t taste anything');
like($prompt, qr/"stinging"/, 'the prompt names the sting');
like($prompt, qr/"taste_loss"/, 'and the lost taste');

# ---------------------------------------------------------------- the clean
my $clean = Manager::_health_feel_clean({
	observations => [ {
		feeling => 'eczema', kind => 'rash', symptom => 'eczema',
		zone => 'hand_right', part => 'back_of_hand', extent => 'patch',
		severity_word => 'bad', pattern => 'intermittent', onset => 'days',
		trend => 'better', evidence => 'sign', certainty => 'stated',
		care => 'check', treatment => 'anzupgo cream', treatment_response => 'better',
		quote => 'my right hand has pretty bad eczema',
	} ],
});
is(scalar @{$clean}, 1, 'one observation is cleaned');
is($clean->[0]{'symptom'}, 'eczema', 'the descriptor survives');
is($clean->[0]{'kind'}, 'rash', 'with its family');
is($clean->[0]{'evidence'}, 'sign', 'and the evidence');
is($clean->[0]{'care'}, 'check', 'and the care');
is($clean->[0]{'treatment'}, 'anzupgo cream', 'and the treatment');
is($clean->[0]{'intensity'}, 75, 'a bad severity fills the intensity');

my $unknown = Manager::_health_feel_clean({
	observations => [ { feeling => 'itchy', zone_raw => 'tail', symptom => 'itchy' } ],
});
is($unknown->[0]{'zone_raw'}, 'tail', 'an unknown body word is preserved, not dropped');
ok(!defined $unknown->[0]{'zone'}, 'and the zone stays empty');

# A descriptor outside the closed shelf keeps the person's own words.
my $bespoke = Manager::_health_feel_clean({
	observations => [ { feeling => 'zapping', kind => 'pain', zone => 'head', symptom => 'zapping' } ],
});
is($bespoke->[0]{'custom'}, 'zapping', 'an unknown descriptor is kept as custom words');
ok(!defined $bespoke->[0]{'symptom'}, 'and is not forced into a closed symptom id');
is($bespoke->[0]{'kind'}, 'pain', 'the broad kind still carries the glow');

{
	local *subs::setting_grabber = sub {
		return encode_json([ { zone => 'head', kind => 'pain', custom => 'electric zaps', ts => 1_764_000_000_000 } ]);
	};
	my $stored = Manager::_health_experiences();
	is($stored->[0]{'custom'}, 'electric zaps', 'the stored experience keeps the custom words');
}

# ---------------------------------------------------------------- promotion
# The third use of the same custom words joins the shelf with a stable id,
# its own label and the places it was used.
{
	my %store;
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $store{ $o->{'setting'} } // '';
	};
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$store{ $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	my @notes;
	for my $n (1 .. 3) {
		push @notes, subs::health_symptom_custom_note({
			custom => $n == 2 ? 'Electric  zaps' : 'Electric zaps',
			kind => 'pain', zone => 'head', now => 1_764_000_000_000 + $n,
		});
	}
	is($notes[0]{'count'}, 1, 'the first use counts');
	ok(!$notes[0]{'promoted'}, 'and does not promote');
	is($notes[1]{'count'}, 2, 'the second use counts the same phrase');
	ok(!$notes[1]{'promoted'}, 'and still does not promote');
	is($notes[2]{'count'}, 3, 'the third use counts');
	ok($notes[2]{'promoted'}, 'and promotes');
	my $id = $notes[2]{'id'} // '';
	like($id, qr/^custom_electric_zaps$/, 'the id is a stable custom slug');
	is($notes[2]{'kind'}, 'pain', 'the broad kind is kept');
	my $meta = subs::health_symptom_meta($id);
	ok(ref $meta eq 'HASH' && $meta->{'promoted'}, 'the promoted id is a shelf descriptor');
	my @head = map { $_->{'id'} } @{ subs::health_symptom_candidates('head', '') };
	ok(grep { $_ eq $id } @head, 'it appears on the part where it was used');
	my @hand = map { $_->{'id'} } @{ subs::health_symptom_candidates('hand_left', '') };
	ok(!grep { $_ eq $id } @hand, 'and not on an unrelated part');
	is(subs::health_symptom_promoted_id('Electric  Zaps'), $id, 'the words find the promoted id');
	my @terms = map { $_->{'id'} } @{ subs::health_symptom_terms() };
	ok(grep { $_ eq $id } @terms, 'the parser vocabulary carries it');
}

# ---------------------------------------------------------------- the write
my @wrote;
{
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @wrote, $a; return { uuid => 'feel-shelf' }; };
	my $r = subs::health_feel_write(undef, {
		feeling => 'eczema', subtype => 'physical', kind => 'rash', symptom => 'eczema',
		zone => 'hand_right', person => 'jon_ferwerda', source => 'self',
		evidence => 'sign', pattern => 'intermittent', onset => 'days',
		treatment => 'anzupgo cream', treatment_response => 'better',
	});
	ok($r->{'ok'}, 'the writer accepts the descriptor');
	my $data = eval { decode_json($wrote[0]{'data'}) } || {};
	is($data->{'symptom'}, 'eczema', 'the row keeps the descriptor');
	is($data->{'evidence'}, 'sign', 'and the evidence');
	is($data->{'treatment'}, 'anzupgo cream', 'and the treatment');

	@wrote = ();
	my $custom = subs::health_feel_write(undef, {
		feeling => 'zapping', subtype => 'physical', kind => 'pain',
		custom => 'electric zaps', zone => 'head', person => 'jon_ferwerda', source => 'self',
	});
	ok($custom->{'ok'}, 'the writer accepts custom words');
	my $cdata = eval { decode_json($wrote[0]{'data'}) } || {};
	is($cdata->{'custom'}, 'electric zaps', 'the row keeps the custom words');
}

# ---------------------------------------------------------------- the Guide
# A physical sentence said to the Guide becomes the descriptors it names, not
# one coarse "sore" row. The passive read is the same vocabulary the window uses.
{
	local *subs::health_guide_feel_on = sub { return 1 };
	local *subs::controller_builder = sub { return undef };
	my @guide_writes;
	local *Manager::appointment_writer = sub {
		my ($c, $a) = @_;
		push @guide_writes, $a;
		return { uuid => 'g' . scalar @guide_writes };
	};
	my $g = subs::health_guide_feel({
		question => "My tongue stings and I can't taste anything",
		conversation => 'c1', surface => 'act',
	});
	ok($g->{'ok'}, 'the Guide reads a physical sentence');
	is(scalar @guide_writes, 2, 'the sting and the lost taste are two observations');
	my @data = map { eval { decode_json($_->{'data'}) } || {} } @guide_writes;
	my ($sting) = grep { ($_->{'symptom'} // '') eq 'stinging' } @data;
	my ($taste) = grep { ($_->{'symptom'} // '') eq 'taste_loss' } @data;
	ok($sting, 'the sting keeps its descriptor');
	ok($taste, 'the lost taste keeps its descriptor');
}

# ---------------------------------------------------------------- the derivation
# The finer recurrence is a Datalog relation over the descriptor, not only the
# broad kind, so "itchy upper back" three times is its own fact.
{
	my $now = 1_000_000_000_000;
	my @exp = map {
		{ person => 'jon', zone => 'upper_back', kind => 'itch', symptom => 'itchy',
			severity => 0.6, ts => $now - $_ * 3600 * 1000 }
	} (1, 10, 40);
	my $d = subs::health_logic_derive({
		now => $now, since => $now - 7 * 24 * 3600 * 1000, person => 'jon',
		experiences => \@exp, feel_rows => [], summary => {}, calendar => [],
	});
	ok($d->{'ok'}, 'the derivation runs');
	my ($recur) = grep { ($_->[2] // '') eq 'upper_back' && ($_->[3] // '') eq 'itchy' }
		@{ $d->{'recur_symptom'} || [] };
	ok($recur, 'three itchy upper backs are a symptom recurrence');
}

# ---------------------------------------------------------------- the check-in
my @experiences = (
	{ uuid => 'e1', kind => 'itch', zone => 'upper_back', symptom => 'itchy',
		severity => 0.6, ts => 1000, feeling => 'itchy' },
);
my $derived = { recur_symptom => [ [ 'recur_symptom', 'jon_ferwerda', 'ear_left', 'popping', '2026-12-12' ] ] };
my $questions = Manager::_health_checkin_questions($derived, \@experiences);
ok(ref $questions eq 'ARRAY' && @{$questions} >= 2, 'the check-in has questions');
my ($exp_q) = grep { ($_->{'kind'} // '') eq 'experience' } @{$questions};
ok($exp_q, 'one asks about the current record');
like($exp_q->{'question'}, qr/itchy/i, 'naming the descriptor');
is($exp_q->{'say'}{'gone'}, 'my upper back is gone: itchy', 'and its answer is an everyday phrase');
my ($recur_q) = grep { ($_->{'kind'} // '') eq 'recur' } @{$questions};
ok($recur_q, 'one asks about the recurrence');
like($recur_q->{'question'}, qr/popping/i, 'naming the repeated descriptor');
is($recur_q->{'say'}{'back'}, 'my ear left is back: popping or clicking', 'with a phrase the writer understands');

my $custom_q = Manager::_health_checkin_questions({}, [
	{ uuid => 'e9', kind => 'pain', zone => 'head', custom => 'electric zaps', severity => 0.5, ts => 1 },
]);
like($custom_q->[0]{'question'}, qr/electric zaps/i, 'a custom descriptor is asked about in its own words');
is($custom_q->[0]{'say'}{'gone'}, 'my head is gone: electric zaps', 'and answered in its own words');

# One answer refreshes the record instead of adding a second glow.
{
	my @kept = ( { %{ $experiences[0] } } );
	local *Manager::_health_experiences = sub { return [ map { { %{$_} } } @kept ] };
	local *Manager::_health_appointment_sessions = sub { return {} };
	local *Manager::_health_stop_session = sub { return 1 };
	my @feel;
	local *Manager::_health_feel_write = sub { push @feel, { %{ $_[1] } }; return { ok => 1, appointment => { feeling => $_[1]{'feeling'} } } };
	my $r = Manager::_health_checkin_answer(SymptomController->new(), 'exp:e1', 'better', 'jon_ferwerda', 'self');
	ok($r->{'ok'}, 'a check-in answer is accepted');
	is(scalar @{ $r->{'experiences'} }, 1, 'the record is kept, not duplicated');
	cmp_ok($r->{'experiences'}[0]{'severity'}, '<', 0.6, 'its severity falls');
	is($r->{'experiences'}[0]{'trend'}, 'better', 'and it says better');
	is($feel[0]{'notes'}, 'check-in: itchy at the upper back - better', 'the feeling records the exchange');
}

done_testing();
