$(document).on('click', '.office_tab', function() {
	officeSurfaceFilter = $(this).attr('data-surface') || '';
	officeTabsPaint();
	officeFileFilter();
});

$(document).on('click', '.office_file_row', function() {
	var row = $(this);
	officePreviewLoad(
		row.attr('data-file'),
		row.attr('data-type') || 'office',
		row.attr('data-surface') || '',
		row.attr('data-name') || '',
		row.attr('data-size') || ''
	);
});

$(document).on('click', '#office_download', function() {
	var file = $('#office').attr('data-file') || '';
	if (!file) { return; }
	window.location = '/manager/download_file?app=office&file=' + encodeURIComponent(file);
});

$(document).on('click', '#office_open_with', function() {
	var file = $('#office').attr('data-file') || '';
	if (!file) { return; }
	var type = $('#office').attr('data-type') || 'office';
	$.ajax({
		url: '/manager/folders/open_with',
		type: 'POST',
		data: {
			timestamp: Date.now(),
			folders: JSON.stringify({ selected: [{ path: file, type: type }], path: file, type: type })
		}
	});
});
