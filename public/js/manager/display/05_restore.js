// A restored Display window arrives from the windows store without the opener's
// success callback, so bind every display window once this app's parts are
// loaded. The observer covers a window inserted after the chunk loaded; an
// already-present window binds on the first tick.
function displayBindIfPresent() {
	$('.wind[app="display"]').each(function() {
		var w = $(this);
		if (w.data('display_bound')) { return; }
		displayBind(w);
	});
}
if ($('.wind[app="display"]').length) {
	setTimeout(displayBindIfPresent, 0);
}
else if (window.MutationObserver) {
	var display_bind_observer = new MutationObserver(function () {
		if ($('.wind[app="display"]').length) {
			display_bind_observer.disconnect();
			displayBindIfPresent();
		}
	});
	display_bind_observer.observe(document.documentElement, { childList: true, subtree: true });
}
