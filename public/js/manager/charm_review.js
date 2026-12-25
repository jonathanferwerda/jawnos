// Charm review dialog: an Oracle/taste finding can open this small house dialog,
// show the evidence, and send the owner's assessment back to the owning claim,
// job task or agent team through /manager/intelligence/claims/feedback.

(function () {
	function esc(value) {
		return $('<div>').text(value == null ? '' : String(value)).html();
	}

	function safeArtifact(value) {
		value = value == null ? '' : String(value);
		return /^(?:\/|https?:|data:image\/)/i.test(value) ? value : '';
	}

	function field(name, value) {
		return '<input type="hidden" name="' + name + '" value="' + esc(value) + '">';
	}

	function openCharmReview(finding) {
		finding = finding && typeof finding === 'object' ? finding : {};
		var artifact = safeArtifact(finding.artifact);
		var detail = finding.detail || finding.message || '';
		var title = finding.title || finding.rule || jawnosT('Charm review');
		var baseline = finding.baseline && typeof finding.baseline === 'object' ? finding.baseline : {};
		var bstatus = baseline.status || finding.baseline_status || '';
		var breason = baseline.reason || baseline.accepted_reason || finding.baseline_reason || finding.accepted_reason || '';
		var bexpires = baseline.expires || finding.baseline_expires || finding.expires || '';
		var bowner = baseline.owner || finding.owner || '';
		var bcount = baseline.count || finding.baseline_count || '';
		var baseline_html = '';
		if (bstatus) {
			var bword = (bstatus === 'accepted' || bstatus === 'excess') ? jawnosT('Accepted baseline')
				: bstatus === 'expired' ? jawnosT('Baseline expired')
				: bstatus === 'fixed' ? jawnosT('Fixed finding')
				: jawnosT('New finding');
			baseline_html = '<div class="charm_review_baseline" data-baseline-status="' + esc(bstatus) + '"><b>' + esc(bword) + '</b>'
				+ (bexpires ? ' · ' + esc(jawnosT('expires')) + ' ' + esc(bexpires) : '')
				+ (bowner ? ' · ' + esc(bowner) : '')
				+ (bcount ? ' · ' + esc(jawnosT('count')) + ' ' + esc(bcount) : '')
				+ (breason ? '<br><span class="charm_review_baseline_reason">' + esc(breason) + '</span>' : '')
				+ '</div>';
		}

		var html =
			'<form id="charm_review_form" class="charm_review" data-rule="' + esc(finding.rule) + '" data-route="' + esc(finding.route) + '" data-baseline-status="' + esc(bstatus) + '">' +
				field('job', finding.job) +
				field('claim', finding.claim_id || finding.claim) +
				field('route', finding.route) +
				field('rule', finding.rule) +
				field('artifact', finding.artifact) +
				field('baseline_status', bstatus) +
				field('baseline_reason', breason) +
				field('baseline_expires', bexpires) +
				field('baseline_count', bcount) +
				'<input type="hidden" name="assessment" value="">' +
				'<p class="charm_review_lead">' + jawnosT('How does this look? Your note goes back to the agent or team.') + '</p>' +
				'<div class="charm_review_finding">' +
					'<b>' + esc(title) + '</b>' +
					(finding.route ? ' <span class="charm_review_route">· ' + esc(finding.route) + '</span>' : '') +
					(detail ? '<br><span class="charm_review_detail">' + esc(detail) + '</span>' : '') +
				'</div>' +
				baseline_html +
				(artifact ? '<div class="charm_review_artifact"><img src="' + esc(artifact) + '" alt="' + jawnosT('Review artifact') + '"></div>' : '') +
				(!artifact && finding.artifact ? '<p class="charm_review_artifact_path">' + esc(finding.artifact) + '</p>' : '') +
				'<label class="charm_review_to">' + jawnosT('Deliver to') +
					'<input name="to" value="' + esc(finding.to || finding.task || finding.agent || '') + '" placeholder="claim id, job task, agent or team address">' +
				'</label>' +
				'<div class="charm_review_choices" role="group" aria-label="' + jawnosT('Assessment') + '">' +
					'<button type="button" class="hover charm_review_choice" data-assessment="charm">' + jawnosT('Charm') + '</button>' +
					'<button type="button" class="hover charm_review_choice" data-assessment="not_charm">' + jawnosT('Not charm') + '</button>' +
					'<button type="button" class="hover charm_review_choice" data-assessment="false_positive">' + jawnosT('False positive') + '</button>' +
				'</div>' +
				'<label class="charm_review_reason">' + jawnosT('Note') +
					'<textarea name="reason" rows="4" placeholder="' + jawnosT('What should the agent keep, fix, or ignore?') + '"></textarea>' +
				'</label>' +
				'<div class="charm_review_status" aria-live="polite"></div>' +
				'<div class="charm_review_actions">' +
					'<button type="submit" class="ok" id="charm_review_submit">' + jawnosT('Send feedback') + '</button>' +
				'</div>' +
			'</form>';

		if (typeof jawnosAlert === 'function') {
			jawnosAlert(html, { title: jawnosT('Charm review') });
		}
		else {
			$('#alert').html(html).removeAttr('hidden');
			$('#alert_dialog').removeAttr('hidden').show();
		}
	}

	window.jawnosCharmReviewOpen = openCharmReview;

	$(document).on('click', '.charm_review_choice', function () {
		var button = $(this);
		var form = button.closest('form');
		form.find('[name=assessment]').val(button.attr('data-assessment'));
		form.find('.charm_review_choice').removeClass('selected');
		button.addClass('selected');
	});

	$(document).on('submit', '#charm_review_form', function (event) {
		event.preventDefault();
		$('#charm_review_submit').trigger('click');
	});

	$(document).on('click', '#charm_review_submit', function () {
		var form = $('#charm_review_form');
		if (!form.length) { return; }
		var status = form.find('.charm_review_status');
		var assessment = form.find('[name=assessment]').val();
		var to = $.trim(form.find('[name=to]').val() || '');
		var reason = form.find('[name=reason]').val() || '';

		if (!to) { status.text(jawnosT('Choose where the feedback should go.')); return; }
		if (!assessment) { status.text(jawnosT('Pick Charm, Not charm, or False positive.')); return; }
		if (assessment !== 'charm' && !$.trim(reason)) {
			status.text(jawnosT('Add a short reason so the agent knows what to fix or why this is a false positive.'));
			return;
		}

		var data = {
			to: to,
			job: form.find('[name=job]').val(),
			claim: form.find('[name=claim]').val(),
			route: form.find('[name=route]').val(),
			rule: form.find('[name=rule]').val(),
			artifact: form.find('[name=artifact]').val(),
			assessment: assessment,
			reason: reason,
			baseline_status: form.find('[name=baseline_status]').val(),
			baseline_reason: form.find('[name=baseline_reason]').val(),
			baseline_expires: form.find('[name=baseline_expires]').val(),
			baseline_count: form.find('[name=baseline_count]').val()
		};

		status.text(jawnosT('Sending...'));
		$.post('/manager/intelligence/claims/feedback', data)
			.done(function (res) {
				if (res && res.ok) {
					jawnosAlert('<p>' + jawnosT('Sent back to the house.') + '</p>', { title: jawnosT('Charm review') });
				}
				else {
					var errors = (res && (res.errors || []).join('; ')) || (res && res.error) || jawnosT('Could not send feedback.');
					status.text(errors);
				}
			})
			.fail(function (xhr) {
				var res = xhr && xhr.responseJSON;
				var errors = (res && (res.errors || []).join('; ')) || (res && res.error) || jawnosT('Could not send feedback.');
				status.text(errors);
			});
	});

	// Future server pushes and QA/report pages can trigger the same dialog with:
	// $(document).trigger('charm:review', [finding]);
	$(document).on('charm:review', function (event, finding) {
		openCharmReview(finding);
	});
}());
