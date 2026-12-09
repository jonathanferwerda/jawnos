// docx-preview draws a DOM. Keep that DOM away from the manager: drop the nodes
// that could act, take the hyperlinks out, and move the rest into a frame with
// no scripts, no same-origin and a CSP that admits only data: pictures/styles.
function officeDocxFrame(html) {
	var frame = document.createElement('iframe');
	frame.className = 'office_docx_frame';
	frame.setAttribute('sandbox', '');
	frame.setAttribute('referrerpolicy', 'no-referrer');
	frame.setAttribute('title', officeSelected.name || 'Word document');
	frame.srcdoc = '<!doctype html><html><head><meta charset="utf-8">'
		+ '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; img-src data:; style-src \'unsafe-inline\' data:; font-src data:; connect-src \'none\'; frame-src \'none\'; object-src \'none\'; script-src \'none\';">'
		+ '<style>html,body{margin:0;padding:0;background:#fff;color:#111;font-family:system-ui,-apple-system,Segoe UI,sans-serif;}body{padding:12px;}</style>'
		+ '</head><body>' + html + '</body></html>';
	return frame;
}

function officeDocxPreview(file, ext) {
	if (!/^(docx|docm|dotx)$/i.test(ext)) {
		officeUnavailable('This Word format has no local preview yet. Download it or open it with another app.');
		return;
	}
	officeEnsureWriter(function() {
		officeFetch(file, function(buffer) {
			try {
				var holder = document.createElement('div');
				docx.renderAsync(buffer, holder, null, {
					className: 'office_docx',
					inWrapper: true,
					ignoreWidth: false,
					ignoreHeight: false,
					useBase64URL: true
				}).then(function() {
					$(holder).find('script, iframe, object, embed, link, meta, base, form').remove();
					$(holder).find('a').removeAttr('href');
					$(holder).find('*').removeAttr('onclick onload onerror onmouseover onfocus');
					officePreviewBody().empty().append(officeDocxFrame(holder.innerHTML));
					officeStatus('');
				}).catch(function() {
					officeStatus(jawnosT('The Word preview could not be drawn; download it instead.'), true);
				});
			}
			catch (e) {
				officeStatus(jawnosT('The Word preview could not be drawn; download it instead.'), true);
			}
		}, function() {
			officeStatus(jawnosT('The file could not be read.'), true);
		});
	}, function() {
		officeStatus(jawnosT('The Word preview library did not load.'), true);
	});
}

