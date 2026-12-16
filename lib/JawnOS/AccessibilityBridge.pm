package JawnOS::AccessibilityBridge;

# A tiny controller stand-in used when a house helper (the accessibility
# selection/transcript actions) saves something through the Notes app's own
# route actions: Manager::action_24950 (/manager/note_save) and
# Manager::action_24989 (/manager/note_to_appt). Those actions already know how
# to validate categories, encrypt appointment notes and refresh open windows;
# this bridge only supplies param() and captures the JSON render() answer.
use strict;
use warnings;

sub new {
	my ($class) = @_;
	return bless { params => {}, json => undef }, $class;
}

sub param {
	my ($self, $name, $value) = @_;
	$self->{'params'}->{$name} = $value if @_ > 2;
	return $self->{'params'}->{$name};
}

sub render {
	my ($self, %args) = @_;
	$self->{'json'} = $args{'json'} if exists $args{'json'};
	return $self;
}

sub session { return '' }
sub stash { return undef }

sub call_action {
	my ($class, $action, $params) = @_;
	$params = {} unless ref $params eq 'HASH';
	$action = '' unless defined $action;
	my $self = ref($class) ? $class : $class->new();
	$self->{'params'} = { %{$params} };
	$self->{'json'} = undef;
	no strict 'refs';
	my $sub = \&{"Manager::$action"};
	$sub->($self);
	return ref $self->{'json'} eq 'HASH' ? $self->{'json'} : {};
}

1;
