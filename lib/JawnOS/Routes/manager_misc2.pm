package JawnOS::Routes::manager_misc2;

use strict;
use warnings;

sub routes {
	return (
	[7112, 'post', '/manager/magazine/publishing_receive', 'action_7112'],
	[7170, 'post', '/manager/editor/save', 'action_7170'],
	[7226, 'post', '/manager/editor/delete', 'action_7226'],
	[99990, 'post', '/manager/editor/ai_generate', 'action_99990'],
	[7767, 'get', '/manager/debrief_grabber', 'action_7767'],
	[9001, 'get', '/manager/debrief', 'action_9001'],
	[9002, 'post', '/manager/debrief', 'action_9002'],
	[7783, 'post', '/manager/close_all', 'action_7783'],
	[7845, 'get', '/manager/network', 'action_7845'],
	[7846, 'get', '/manager/controller/snapshot', 'action_7846'],
		[7847, 'get', '/manager/network/p2p', 'action_7847'],
	[7849, 'get', '/manager/network/bluetooth/status', 'action_7849'],
	[7852, 'post', '/manager/network/bluetooth/scan', 'action_7852'],
	[7855, 'post', '/manager/network/bluetooth/action', 'action_7855'],
	[7857, 'get', '/manager/network/status', 'action_7857'],
	[7863, 'post', '/manager/network/wifi_scan', 'action_7863'],
	[7865, 'post', '/manager/network/manage', 'action_7865'],
	[7867, 'post', '/manager/network/profile', 'action_7867'],
	[7869, 'post', '/manager/network/profile/remove', 'action_7869'],
	[7871, 'post', '/manager/network/apply', 'action_7871'],
	[7874, 'post', '/manager/network/wifi_connect', 'action_7874'],
	[7894, 'post', '/manager/network/wifi_disconnect', 'action_7894'],
	[7917, 'post', '/manager/network/radio', 'action_7917'],
	[7928, 'post', '/manager/network/interface', 'action_7928'],
	[7940, 'post', '/manager/network/vpn', 'action_7940'],
	[7943, 'get', '/manager/network/public_ip', 'action_7943'],
	[7944, 'post', '/manager/network/public_ip_lookup', 'action_7944'],
	[7946, 'get', '/manager/network/derp_public', 'action_7946'],
	[7947, 'post', '/manager/network/derp_public', 'action_7947'],
	[99757, 'get', '/manager/network/internet', 'action_99757'],
	[7994, 'get', '/manager/time_jump', 'action_7994'],
	[8094, 'post', '/manager/pay/setting', 'action_8094'],
	[8127, 'post', '/manager/pay/test', 'action_8127'],
	[8131, 'post', '/manager/pay/interac/scan', 'action_8131'],
	[8135, 'post', '/manager/pay/interac/record', 'action_8135'],
	[8139, 'post', '/manager/pay/interac/ignore', 'action_8139'],
	[8143, 'post', '/manager/pay/interac/token', 'action_8143'],
	[8965, 'get', '/manager/webauthn/list', 'action_8965'],
	[8987, 'post', '/manager/webauthn/register/begin', 'action_8987'],
	[9012, 'post', '/manager/webauthn/register/finish', 'action_9012'],
	[9050, 'post', '/manager/webauthn/remove', 'action_9050'],
	[9070, 'post', '/manager/webauthn/enroll_link', 'action_9070'],
	[9172, 'post', '/manager/webauthn/login/begin', 'action_9172'],
	[9190, 'post', '/manager/webauthn/login/finish', 'action_9190'],
	[9241, 'post', '/manager/tls/issue', 'action_9241'],
	[9253, 'get', '/manager/tls/status', 'action_9253'],
	[9711, 'get', '/manager/rsync_pack', 'action_9711'],
	[9720, 'post', '/manager/rsync_unpack', 'action_9720'],
	[9743, 'get', '/manager/backup_serve', 'action_9743'],
	[9301, 'get', '/manager/remote', 'action_9301'],
	[9302, 'post', '/manager/remote/start', 'action_9302'],
	# The video engine's remote viewer transport (signaling stays page-side).
	[9311, 'post', '/manager/remote_engine', 'action_9311'],
	[9306, 'post', '/manager/remote/revoke', 'action_9306'],
	# Remote access from an appointment: mint an 8-character code the customer
	# types at the customer site, list the waiting sessions, and confirm one so
	# the House joins the room and the screen appears.
	[9307, 'post', '/manager/remote_access/generate', 'action_9307'],
	[9308, 'get', '/manager/remote_access/pending', 'action_9308'],
	[9309, 'post', '/manager/remote_access/confirm', 'action_9309'],
	# A customer-initiated help session: the operator types the code the customer
	# read to them, the House signs the redeem, and the viewer opens on the room.
	[9310, 'post', '/manager/remote/help', 'action_9310'],
	[9303, 'websocket', '/manager/remote/ws', 'action_9303'],
	# The public, code-gated invite the customer's launcher redeems for a switch
	# room and one-use pass. It sits outside /manager because the customer has no
	# JawnOS session; the code is the credential and it is spent once.
	[9305, 'get', '/invite/:code', 'action_9305'],
	# The house volume relay's read and set, for the voice bridge: the same
	# output level a watch or deck tap moves (see Domain::Pay2 volume_relay).
	[45411, 'get', '/manager/volume', 'action_45411'],
	[45412, 'post', '/manager/volume/set', 'action_45412'],
	);
}

1;
