# tests-for: lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Loader.pm
# covers:    one canonical "me" across the house. The explicit voice_self
#           setting wins, then the old me/my_name spelling, then the established
#           Jon Ferwerda person. A paired-device or ticket row with no app is
#           mapped to that person instead of becoming a second self; the
#           alternate app spelling and the legacy "me" app are aliases; a real
#           guest row is left alone. The voice funnel's identity and prompt read
#           the same resolver, so the Guide, Pen, People and the self records
#           name one person.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;

subs::preload($_) for qw(
	self_identity self_person self_app self_name self_uuid self_aliases
	self_person_for_session self_is_device_person self_identity_prompt
	voice_funnel_identity voice_funnel_identity_prompt voice_funnel_self_app
	format_name unformat_name setting_grabber db_select person_privilege
);

package FakeRows;
sub new { return bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }

package main;

my @PEOPLE = (
	{ uuid => 'jon-old', app => 'jon_ferwerda', name => 'Jonathan Ferwerda', status => 'active', created => '100' },
	{ uuid => 'jon-new', app => 'jon_ferwerda', name => 'Jonathan Ferwerda', status => 'active', created => '200' },
	{ uuid => 'alt-1',   app => 'jonathan_ferwerda', name => 'Jonathan Ferwerda', status => 'active', created => '150' },
	{ uuid => 'owner',   app => 'goujawn', name => 'goujawn', status => 'active', created => '50' },
	{ uuid => 'dev-1',   app => '', name => 'desktop', status => 'active', created => '300', privilege => 'citizen' },
	{ uuid => 'dev-2',   app => '', name => 'jonathan_ferwerda', status => 'active', created => '301', privilege => 'citizen' },
	{ uuid => 'guest-1', app => '', name => 'Alice Guest', status => 'active', created => '302', privilege => 'guest' },
	{ uuid => 'alice',   app => 'alice', name => 'Alice Guest', status => 'active', created => '303', privilege => 'guest' },
);
our %SETTINGS = (
	'jon_ferwerda/aka' => 'Jon,me,jonathan_ferwerda',
	'me/name'          => 'Me',
);

local *subs::db_select = sub {
	my ($table) = @_;
	return FakeRows->new([ map { { %$_ } } @PEOPLE ]) if ($table // '') eq 'people';
	return FakeRows->new([]);
};
local *subs::setting_grabber = sub {
	my ($q) = @_;
	my $key = ($q->{'app'} // '') . '/' . ($q->{'setting'} // '');
	return $SETTINGS{$key} // '';
};

my $id = &subs::self_identity();
is($id->{'app'}, 'jon_ferwerda', 'the established person is the canonical self');
is($id->{'name'}, 'Jonathan Ferwerda', 'the display name comes from the people row');
is($id->{'uuid'}, 'jon-old', 'the oldest copy of the app is the identity');
is(&subs::self_app(), 'jon_ferwerda', 'self_app is the canonical app');
is(&subs::self_name(), 'Jonathan Ferwerda', 'self_name is the person');
is(&subs::self_uuid(), 'jon-old', 'self_uuid is the canonical row');
ok((grep { $_ eq 'me' } @{ &subs::self_aliases() }), '"me" is an alias');
ok((grep { $_ eq 'jon' } @{ &subs::self_aliases() }), '"jon" is an alias');
ok((grep { $_ eq 'jonathan_ferwerda' } @{ &subs::self_aliases() }),
	'the alternate app spelling is an alias');
like(&subs::self_identity_prompt(), qr/Jonathan Ferwerda/,
	'the identity prompt names the person');
like(&subs::self_identity_prompt(), qr/jon_ferwerda/,
	'and names the app their records live under');

# A paired device / ticket row carries no app and is not a second person.
my ($device) = grep { $_->{'uuid'} eq 'dev-1' } @PEOPLE;
my $settled = &subs::self_person_for_session($device);
is($settled->{'uuid'}, 'jon-old', 'a "desktop" session row maps to the person');
ok(&subs::self_is_device_person($device), 'and is recognised as a device row');

my ($named_device) = grep { $_->{'uuid'} eq 'dev-2' } @PEOPLE;
is(&subs::self_person_for_session($named_device)->{'uuid'}, 'jon-old',
	'a session row named with the person spelling maps to the person');

my ($alternate) = grep { $_->{'uuid'} eq 'alt-1' } @PEOPLE;
is(&subs::self_person_for_session($alternate)->{'uuid'}, 'jon-old',
	'the alternate app spelling is the same person');

my ($guest) = grep { $_->{'uuid'} eq 'guest-1' } @PEOPLE;
is(&subs::self_person_for_session($guest)->{'uuid'}, 'guest-1',
	'a real guest row is left as themselves');
my ($guest_app) = grep { $_->{'uuid'} eq 'alice' } @PEOPLE;
is(&subs::self_person_for_session($guest_app)->{'uuid'}, 'alice',
	'a guest construct is left as themselves');

# The voice funnel reads the same identity.
my $voice = &subs::voice_funnel_identity();
is($voice->{'app'}, 'jon_ferwerda', 'the voice funnel uses the canonical self');
is(&subs::voice_funnel_self_app(), 'jon_ferwerda', 'and its self-app wrapper');
like(&subs::voice_funnel_identity_prompt(), qr/Jonathan Ferwerda/,
	'the voice prompt names the person');

# An explicit setting wins over the fallback, and the old my_name spelling is
# still honoured for an install that has not moved yet.
{
	local %SETTINGS = (%SETTINGS, '__president/voice_self' => 'jonathan_ferwerda');
	is(&subs::self_identity()->{'app'}, 'jonathan_ferwerda',
		'an explicit voice_self setting wins');
}
{
	local %SETTINGS = (%SETTINGS, 'me/my_name' => 'Jon Ferwerda');
	is(&subs::self_identity()->{'app'}, 'jon_ferwerda',
		'the old me/my_name spelling still resolves the person');
}

# A person construct row is not normally a login row, but the canonical self is
# the principal even with no privilege column; a guest stays a guest.
is(&subs::person_privilege({ uuid => 'jon-old', app => 'jon_ferwerda' }), 'citizen',
	'the canonical self wears citizen');
is(&subs::person_privilege({ uuid => 'guest-1', app => '', privilege => 'guest' }), 'guest',
	'a guest row is not raised');

# One identity per request: with the request memo on, a second resolve is the
# cached answer even if the people rows move under it; clearing the cache (as
# the dispatch hooks do) resolves again. Callers get a copy, so mutating a
# returned row cannot poison the next caller's answer.
{
	local $subs::setting_memo_on = 1;
	%subs::self_identity_cache = ();
	my $first = &subs::self_identity();
	is($first->{'uuid'}, 'jon-old', 'memo on: first resolve computes the identity');
	my @saved_people = @PEOPLE;
	@PEOPLE = grep { $_->{'uuid'} ne 'jon-old' } @PEOPLE;
	my $second = &subs::self_identity();
	is($second->{'uuid'}, 'jon-old', 'memo on: second resolve is the cached identity');
	$second->{'person'}->{'name'} = 'MUTATED';
	is(&subs::self_identity()->{'person'}->{'name'}, 'Jonathan Ferwerda',
		'memo on: callers get a copy, not the cached row');
	%subs::self_identity_cache = ();
	is(&subs::self_identity()->{'uuid'}, 'jon-new',
		'memo cleared: the next resolve reads the rows as they are');
	@PEOPLE = @saved_people;
	%subs::self_identity_cache = ();
}

done_testing();
