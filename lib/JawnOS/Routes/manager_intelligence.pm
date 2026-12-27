package JawnOS::Routes::manager_intelligence;

use strict;
use warnings;

sub routes {
	return (
		[92001, 'get', '/manager/intelligence', 'action_92001'],
		[92002, 'post', '/manager/intelligence/cadence', 'action_92002'],
		[92003, 'post', '/manager/intelligence/spread', 'action_92003'],
		[92005, 'get', '/manager/intelligence/cost_period', 'action_92005'],
		[92006, 'get', '/manager/intelligence/section', 'action_92006'],
		[92007, 'post', '/manager/intelligence/balance_source', 'action_92007'],
		[92008, 'post', '/manager/intelligence/subscription_credits', 'action_92008'],
		[92010, 'get', '/manager/intelligence/claims', 'action_92010'],
		[92013, 'post', '/manager/intelligence/claims_peer', 'action_92013'],
		[92014, 'get', '/manager/intelligence/claims_source', 'action_92014'],
		[92015, 'get', '/manager/intelligence/claims/job', 'action_92015'],
		[92016, 'post', '/manager/intelligence/claims/decompose', 'action_92016'],
		[92017, 'post', '/manager/intelligence/claims/decompose/accept', 'action_92017'],
		[92018, 'post', '/manager/intelligence/claims/prompt', 'action_92018'],
		[92019, 'post', '/manager/intelligence/claims/thread', 'action_92019'],
		[92020, 'post', '/manager/intelligence/claims/ready', 'action_92020'],
		[92021, 'post', '/manager/intelligence/claims/ready/start', 'action_92021'],
		[92022, 'post', '/manager/intelligence/claims/feedback', 'action_92022'],
		[92023, 'post', '/manager/intelligence/claims/charm/notify', 'action_92023'],
		[92024, 'post', '/manager/intelligence/claims/team/assign', 'action_92024'],
		[92025, 'post', '/manager/intelligence/claims/team/return', 'action_92025'],
		[92026, 'post', '/manager/intelligence/claims/team/move', 'action_92026'],
		[92027, 'post', '/manager/intelligence/claims/team/leader', 'action_92027'],
		[92028, 'post', '/manager/intelligence/claims/link', 'action_92028'],
		[92029, 'post', '/manager/intelligence/claims/team/create', 'action_92029'],
		[92030, 'post', '/manager/intelligence/claims/peasant/register', 'action_92030'],
		[92033, 'post', '/manager/intelligence/claims/peasant/remove', 'action_92033'],
		[92032, 'post', '/manager/intelligence/claims/team/delete', 'action_92032'],
		[92034, 'post', '/manager/intelligence/claims/team/close', 'action_92034'],
		[92035, 'post', '/manager/intelligence/claims/team/assign_job', 'action_92035'],
		[92036, 'post', '/manager/intelligence/claims/team/assignment', 'action_92036'],
		[92037, 'get', '/manager/intelligence/claims/teams', 'action_92037'],
		[92038, 'post', '/manager/intelligence/claims/team/queue', 'action_92038'],
		[92039, 'post', '/manager/intelligence/claims/team/play', 'action_92039'],
		[92040, 'post', '/manager/intelligence/claims/team/stop', 'action_92040'],
		[92041, 'post', '/manager/intelligence/claims/report', 'action_92041'],
		# The Guide pill, moved out of the fingerprint-locked Health window.
		[92401, 'get', '/manager/intelligence/persona', 'action_92401'],
		[92402, 'post', '/manager/intelligence/persona/save', 'action_92402'],
		[92403, 'post', '/manager/intelligence/persona/preview', 'action_92403'],
		[92404, 'post', '/manager/intelligence/persona/promote', 'action_92404'],
		[92405, 'post', '/manager/intelligence/persona/revert', 'action_92405'],
		[92406, 'post', '/manager/intelligence/voice', 'action_92406'],
		[92407, 'post', '/manager/intelligence/guide', 'action_92407'],
		[92408, 'post', '/manager/intelligence/face', 'action_92408'],
		[92409, 'post', '/manager/intelligence/gaze', 'action_92409'],
		[92410, 'post', '/manager/intelligence/eye_tracking', 'action_92410'],
		[92411, 'post', '/manager/intelligence/gesture', 'action_92411'],
		[92412, 'post', '/manager/intelligence/eye_pointer', 'action_92412'],
		[92413, 'post', '/manager/intelligence/eye_edge', 'action_92413'],
		[92414, 'post', '/manager/intelligence/eye_drag', 'action_92414'],
		[92415, 'post', '/manager/intelligence/eye_right_click', 'action_92415'],
	);
}

1;
