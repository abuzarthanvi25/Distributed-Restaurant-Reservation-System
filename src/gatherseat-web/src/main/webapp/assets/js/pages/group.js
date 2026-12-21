/* =========================================
   Group booking: one group's members, countdown and the actions the signed-in customer may take
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var noticeEl = document.getElementById('group-notice');
    var statusEl = document.getElementById('group-status');
    var skeletonEl = document.getElementById('group-skeleton');
    var bodyEl = document.getElementById('group-body');
    var countdownEl = document.getElementById('group-countdown');
    var countdownText = document.getElementById('countdown-text');

    var POLL_MS = 5000;
    var groupId = new URLSearchParams(window.location.search).get('id');

    var group = null;
    var secondsLeft = 0;
    var loadedAt = 0;
    var pollTimer = null;
    var tickTimer = null;
    var busy = false;
    var pendingTokens = {};   // one retry token per action while its outcome is unknown

    var longDate = new Intl.DateTimeFormat('en-GB', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

    var STATUS_LABEL = {
        PENDING: 'Waiting for answers',
        CONFIRMED: 'Confirmed',
        CANCELLED: 'Cancelled',
        EXPIRED: 'Expired'
    };
    var RESPONSE_LABEL = { ACCEPTED: 'Accepted', DECLINED: 'Declined', INVITED: 'Waiting' };

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
    }

    function icon(name) { return GSUI.icon(name); }

    function newToken() {
        if (window.crypto && window.crypto.randomUUID) { return window.crypto.randomUUID(); }
        var bytes = new Uint8Array(16);
        window.crypto.getRandomValues(bytes);
        return Array.prototype.map.call(bytes, function (b) { return ('0' + b.toString(16)).slice(-2); }).join('');
    }

    function showStatus(text) {
        statusEl.textContent = text;
        statusEl.className = 'form-error';
        statusEl.setAttribute('role', 'alert');
        statusEl.hidden = !text;
    }

    function showNotice(text, kind) {
        noticeEl.textContent = '';
        noticeEl.className = 'notice notice-' + kind;
        noticeEl.appendChild(icon(kind === 'success' ? 'check-circle' : 'alert'));
        noticeEl.appendChild(el('span', null, text));
        noticeEl.hidden = false;
    }

    // ---- rendering ----

    function detail(iconName, text) {
        var span = el('span');
        span.appendChild(icon(iconName));
        span.appendChild(document.createTextNode(text));
        return span;
    }

    function badge(status) {
        var node = el('span', 'badge status-' + status.toLowerCase());
        node.appendChild(icon(status === 'CONFIRMED' ? 'check-circle' : status === 'PENDING' ? 'clock' : 'x-circle'));
        node.appendChild(document.createTextNode(STATUS_LABEL[status] || status));
        return node;
    }

    function formatCountdown(total) {
        var m = Math.floor(total / 60);
        var s = total % 60;
        return m + ':' + String(s).padStart(2, '0');
    }

    function renderMembers() {
        var list = document.getElementById('group-members');
        list.textContent = '';
        (group.members || []).forEach(function (member) {
            var item = el('li', 'member');
            var avatar = el('span', 'avatar', (member.name || '?').charAt(0).toUpperCase());
            avatar.setAttribute('aria-hidden', 'true');
            item.appendChild(avatar);

            var info = el('div', 'member-info');
            info.appendChild(el('strong', null, member.name + (member.you ? ' (you)' : '')));
            if (member.email) { info.appendChild(el('span', 'muted', member.email)); }
            item.appendChild(info);

            var response = member.response;
            var tag = el('span', 'badge member-' + String(response).toLowerCase());
            tag.appendChild(icon(response === 'ACCEPTED' ? 'check-circle' : response === 'DECLINED' ? 'x-circle' : 'clock'));
            tag.appendChild(document.createTextNode(RESPONSE_LABEL[response] || response));
            item.appendChild(tag);
            list.appendChild(item);
        });
    }

    function actionButton(label, className, handler) {
        var button = el('button', 'btn btn-block ' + className, label);
        button.type = 'button';
        button.addEventListener('click', function () { handler(button); });
        return button;
    }

    function renderActions() {
        var actions = document.getElementById('actions');
        var hint = document.getElementById('actions-hint');
        actions.textContent = '';

        if (group.status === 'CONFIRMED') {
            hint.textContent = 'The table is booked for everyone.';
            var link = el('a', 'btn btn-block', 'View my bookings');
            link.href = GS.ctx + '/my-bookings.jsp';
            actions.appendChild(link);
            return;
        }
        if (group.status !== 'PENDING') {
            hint.textContent = group.status === 'EXPIRED'
                ? 'Not everyone answered in time, so the table was released.'
                : 'This group was cancelled and the table released.';
            var again = el('a', 'btn btn-block btn-secondary', 'Find another table');
            again.href = GS.ctx + '/restaurants.jsp';
            actions.appendChild(again);
            return;
        }

        if (group.organizer) {
            var everyone = group.acceptedCount >= group.guests;
            hint.textContent = everyone
                ? 'Everyone accepted. Confirm to book the table.'
                : 'The table is held until the countdown ends. It is booked as soon as everyone accepts.';
            var confirmBtn = actionButton('Confirm group booking', '', function (b) { run('confirm', b); });
            confirmBtn.disabled = !everyone;
            actions.appendChild(confirmBtn);
            actions.appendChild(actionButton('Cancel and release table', 'btn-danger', function (b) { askCancel(b); }));
        } else if (group.myResponse === 'INVITED') {
            hint.textContent = group.organizerName + ' invited you. If anyone declines, the whole group is cancelled.';
            actions.appendChild(actionButton('Accept', '', function (b) { run('respond', b, 'accept'); }));
            actions.appendChild(actionButton('Decline', 'btn-danger', function (b) { askDecline(b); }));
        } else {
            hint.textContent = 'You accepted. We are waiting for the others.';
        }
    }

    function render() {
        var start = new Date(group.startsAt);
        var end = new Date(group.endsAt);
        document.getElementById('group-title').textContent = group.restaurantName;
        document.title = group.restaurantName + ' group – GatherSeat';

        var details = document.getElementById('group-details');
        details.textContent = '';
        details.appendChild(detail('calendar', longDate.format(start)));
        details.appendChild(detail('clock', timeFormat.format(start) + ' - ' + timeFormat.format(end)));
        details.appendChild(detail('users', group.guests + ' guests'));
        details.appendChild(detail('pin', group.city));
        details.appendChild(detail('user', 'Organized by ' + (group.organizer ? 'you' : group.organizerName)));

        renderTable();

        var badgeSlot = document.getElementById('group-badge');
        badgeSlot.textContent = '';
        badgeSlot.appendChild(badge(group.status));

        document.getElementById('group-progress').textContent = '· ' + group.acceptedCount + ' of ' + group.guests + ' accepted';
        renderMembers();
        renderActions();
        updateCountdown();
    }

    // ---- the table held for the group: where it is, and a button to see it on the map ----

    var PLACEMENT = { WINDOW: 'by the window', BOOTH: 'booth', BAR: 'at the bar', OUTDOOR: 'outdoors', PRIVATE: 'private' };

    function tableText(table) {
        var parts = ['Table ' + table.number, table.seats + ' seats'];
        if (table.area) { parts.push(table.area); }
        if (PLACEMENT[table.placement]) { parts.push(PLACEMENT[table.placement]); }
        return parts.join(' \u00b7 ');
    }

    function renderTable() {
        var box = document.getElementById('group-table');
        var text = document.getElementById('group-table-text');
        var button = document.getElementById('group-table-open');
        if (!group.table) { box.hidden = true; return; }
        var live = group.status === 'PENDING' || group.status === 'CONFIRMED';
        text.textContent = '';
        text.appendChild(icon('layout'));
        text.appendChild(document.createTextNode((live ? '' : 'Was ') + tableText(group.table)));
        box.hidden = false;
        // The map only exists for an upcoming time, and only matters while the table is still held.
        button.hidden = !live || new Date(group.startsAt) <= new Date() || typeof GSFloor === 'undefined';
    }

    document.getElementById('group-table-open').addEventListener('click', function () {
        if (!group || !group.table) { return; }
        var start = new Date(group.startsAt);
        var end = new Date(group.endsAt);
        GSFloor.showTable({
            restaurantId: group.restaurantId,
            slotId: group.slotId,
            guests: group.guests,
            tableId: group.table.id,
            title: 'Your group\u2019s table',
            label: group.restaurantName + ' \u00b7 ' + longDate.format(start) + ' \u00b7 '
                + timeFormat.format(start) + ' - ' + timeFormat.format(end)
        });
    });

    // ---- countdown (seconds come from the database clock, then count down locally) ----

    function remaining() {
        return Math.max(0, secondsLeft - Math.floor((Date.now() - loadedAt) / 1000));
    }

    function updateCountdown() {
        if (!group || group.status !== 'PENDING') {
            countdownEl.hidden = true;
            return;
        }
        var left = remaining();
        countdownEl.hidden = false;
        countdownText.textContent = left > 0
            ? 'Table held for ' + formatCountdown(left) + ' more'
            : 'Time is up. Checking the final status...';
        if (left === 0) { load(); }
    }

    // ---- loading and polling ----

    function schedule() {
        clearTimeout(pollTimer);
        clearInterval(tickTimer);
        if (!group || group.status !== 'PENDING') { return; }
        pollTimer = setTimeout(function () {
            if (document.hidden || busy) { schedule(); return; }
            load();
        }, POLL_MS);
        tickTimer = setInterval(updateCountdown, 1000);
    }

    function load() {
        clearTimeout(pollTimer);
        return GS.api('/api/groups/' + encodeURIComponent(groupId))
            .then(function (body) {
                group = body.data;
                secondsLeft = group.secondsLeft || 0;
                loadedAt = Date.now();
                showStatus('');
                skeletonEl.hidden = true;
                bodyEl.hidden = false;
                render();
            })
            .catch(function (error) {
                skeletonEl.hidden = true;
                if (!group) {
                    bodyEl.hidden = true;
                    showStatus(error.status === 404 ? 'This group does not exist, or you are not part of it.' : error.message);
                } else {
                    showStatus(error.message);
                }
            })
            .then(schedule);
    }

    // ---- actions ----

    function setBusy(button, on) {
        busy = on;
        if (button) {
            button.classList.toggle('is-loading', on);
        }
        Array.prototype.forEach.call(document.querySelectorAll('#actions button'), function (b) { b.disabled = on; });
    }

    /** action: respond | confirm | cancel. For respond, answer is accept | decline. */
    function run(action, button, answer) {
        var key = action + (answer || '');
        var token = pendingTokens[key] || (pendingTokens[key] = newToken());
        var body = { requestId: token };
        if (answer) { body.response = answer; }
        setBusy(button, true);

        return GS.api('/api/groups/' + encodeURIComponent(groupId) + '/' + action, { method: 'POST', body: body })
            .then(function (res) {
                var outcome = res.data && res.data.outcome;
                if (outcome === 'UNKNOWN') {
                    // Keep the token: pressing again repeats the same request instead of making a second one.
                    showNotice(res.message, 'warning');
                } else {
                    delete pendingTokens[key];
                    showNotice(res.message, 'success');
                }
            })
            .catch(function (error) {
                // 409 / 400 / 404 are definite and 503 means it was never delivered: a new attempt gets a new token.
                delete pendingTokens[key];
                showNotice(error.message, 'error');
            })
            .then(function () { setBusy(button, false); return load(); });
    }

    function askCancel(button) {
        GSUI.confirm({
            title: 'Cancel this group?',
            message: 'The held table is released and everyone is told the group was cancelled.',
            confirmText: 'Cancel group',
            cancelText: 'Keep holding',
            danger: true
        }).then(function (yes) { if (yes) { run('cancel', button); } });
    }

    function askDecline(button) {
        GSUI.confirm({
            title: 'Decline this invitation?',
            message: 'When one person declines, the whole group is cancelled and the table is released.',
            confirmText: 'Decline',
            cancelText: 'Go back',
            danger: true
        }).then(function (yes) { if (yes) { run('respond', button, 'decline'); } });
    }

    document.addEventListener('visibilitychange', function () {
        if (!document.hidden && group && group.status === 'PENDING' && !busy) { load(); }
    });

    // Live updates: an event only says "this group changed", so fetch the current state (polling stays as a fallback).
    var refetchTimer = null;
    function refetchSoon() {
        clearTimeout(refetchTimer);
        refetchTimer = setTimeout(function () { if (!busy) { load(); } }, 300);
    }
    if (typeof GSEvents !== 'undefined') {
        GSEvents.on('group_changed', function (event) {
            if (String(event.groupId) === String(groupId)) { refetchSoon(); }
        });
        GSEvents.on('reconnected', refetchSoon);
    }

    if (!/^\d{1,18}$/.test(groupId || '')) {
        skeletonEl.hidden = true;
        showStatus('Open a group from My groups.');
        return;
    }
    load();
});
