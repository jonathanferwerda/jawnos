/* [[js-split]]
   remote.js is the index. The rest live in remote/ in name order:
     01_viewer_iife.js - transport, hello/welcome, the DIVM frame, input and clipboard
     02_webrtc.js - the WebRTC data channel and the JRC1 chunk envelope (section 10)
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// remote.js - the House viewer for docs/remote-desktop-protocol.md.
//
// The agent dials out and speaks JSON text plus the house's 16-byte DIVM
// Motion JPEG frame. This page answers hello with welcome, draws each frame to
// a canvas (dropping a seq that is not newer), batches pointer, key, wheel and
// clipboard events in the controller's canonical vocabulary, and addresses a
// batch to the agent's jti. The transport is either a switch room (the House
// participant's grant) or a plain WebSocket for a loopback test. Nothing of
// the viewer runs on the switch.
