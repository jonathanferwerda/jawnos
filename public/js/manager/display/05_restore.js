// A restored Display window arrives from the windows store without the opener's
// success callback, so bind it once this app's parts are loaded. The observer
// covers a window inserted after the chunk loaded; an already-present window
// binds on the next tick.
function displayBindIfPresent() {
	if (document.getElementById('display')) { displayBind(); }
}
if (document.getElementById('display')) {
	setTimeout(displayBindIfPresent, 0);
}
else if (window.MutationObserver) {
	var display_bind_observer = new MutationObserver(function () {
		if (document.getElementById('display')) {
			display_bind_observer.disconnect();
			displayBind();
		}
	});
	display_bind_observer.observe(document.documentElement, { childList: true, subtree: true });
}
