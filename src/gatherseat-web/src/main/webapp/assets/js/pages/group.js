/* =========================================
   Group booking: members answer, the organizer confirms or cancels before the hold expires
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var POLL_MS = 4000;

    var skeletonEl = document.getElementById('group-skeleton');
    var pageEl = document.getElementById('group-page');
    var missingEl = document.getElementById('group-missing');
    var noticeEl = document.getElementById('group-notice');
    var statusEl = document.getElementById('group-status');
    var titleEl = document.getElementById('group-title');
    var badgeEl = document.getElementById('group-badge');
    var detailsEl = document.getElementById('group-details');
    var timerEl = document.getElementById('group-timer');
    var timerTextEl = document.getElementById('group-timer-text');
    var explainerEl = document.getElementById('group-explainer-text');
    var actionsEl = document.getElementById('group-actions');
    var membersEl = document.getElementById('group-members');
    var ledeEl = document.getElementById('group-lede');

    var groupId = new URLSearchParams(window.location.search).get('id');
    var group = null;            // the latest data from the server
    var loadedAt = 0;            // when it arrived, to count the deadline down without a clock of our own
    var pollTimer = null;
    var tickTimer = null;
    var busy = false;            // a command is in flight
    var tokens = {};             // one retry token per action while its outcome is unknown

    var longDateFormat = new Intl.DateTimeFormat('en-GB', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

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

    function showStatus(text, isError) {
        statusEl.textContent = text;
        statusEl.className = isError ? 'form-error' : 'muted';
        statusEl.hidden = !text;
        if (isError) { statusEl.setAttribute('role', 'alert'); } else { statusEl.removeAttribute('role'); }
    }

    /** kind: success | warning | error */
    function showNotice(text, kind) {
        noticeEl.textContent = '';
        noticeEl.className = 'notice notice-' + kind;
        noticeEl.appendChild(icon(kind === 'success' ? 'check-circle' : 'alert'));
        noticeEl.appendChild(el('span', null, text));
        noticeEl.hidden = false;
    }

    function badge(kind, iconName, label) {
        var node = el('span', 'badge status-' + kind);
        node.appendChild(icon(iconName));
        node.appendChild(document.createTextNode(label));
        return node;
    }

    function detail(iconName, text) {
        var span = el('span');
        span.appendChild(icon(iconName));
        span.appendChild(document.createTextNode(text));
        return span;
    }

    // ---- rendering ----

    function statusBadge(g) {
        switch (g.status) {
            case 'PENDING': return badge('pending', 'clock', 'Waiting for answers');
            case 'CONFIRMED': return badge('confirmed', 'check-circle', 'Confirmed');
            case 'CANCELLED': return badge('cancelled', 'x-circle', 'Cancelled');
            default: return badge('cancelled', 'x-circle', 'Expired');
        }
    }

    function responseBadge(response) {
        if (response === 'ACCEPTED') { return badge('confirmed', 'check-circle', 'Accepted'); }
        if (response === 'DECLINED') { return badge('cancelled', 'x-circle', 'Declined'); }
        return badge('pending', 'clock', 'Waiting');
    }

    function initial(name) { return String(name).trim().charAt(0).toUpperCase(); }

    function explainer(g) {
        var accepted = g.acceptedCount;
        switch (g.status) {
            case 'PENDING':
                if (g.organizer) {
                    return 'Your table is held. ' + accepted + ' of ' + g.guests + ' have joined. Confirm when you are ready ' +
                        '(the booking will be for the ' + accepted + ' who joined), or cancel to release the table.';
                }
                if (g.myResponse === 'ACCEPTED') { return 'You joined. ' + g.organizerName + ' will confirm the booking.'; }
                if (g.myResponse === 'DECLINED') { return 'You declined. You can still change your mind until the hold ends.'; }
                return g.organizerName + ' invited you. Answer before the hold ends or the table is released.';
            case 'CONFIRMED':
                if (g.organizer) { return 'Booked for ' + accepted + '. You can cancel it from My bookings.'; }
                return g.myResponse === 'ACCEPTED'
                    ? 'Your seat is confirmed.'
                    : 'This group is booked. You did not join it.';
            case 'CANCELLED': return 'The organizer cancelled this group and the table was released.';
            default: return 'The hold ended before the group was confirmed, so the table was released.';
        }
    }

    function actionButton(label, className, handler, aria) {
        var button = el('button', className, label);
        button.type = 'button';
        if (aria) { button.setAttribute('aria-label', aria); }
        button.addEventListener('click', function () { handler(button); });
        return button;
    }

    function renderActions(g) {
        actionsEl.textContent = '';
        if (g.status !== 'PENDING') {
            if (g.status === 'CONFIRMED' && g.organizer) {
                var link = el('a', 'btn btn-secondary', 'Open My bookings');
                link.href = GS.ctx + '/my-bookings.jsp';
                actionsEl.appendChild(link);
            }
            return;
        }
        if (g.organizer) {
            actionsEl.appendChild(actionButton('Confirm booking for ' + g.acceptedCount, 'btn', confirmGroup));
            actionsEl.appendChild(actionButton('Cancel group', 'btn btn-danger', cancelGroup));
            return;
        }
        var accept = actionButton(g.myResponse === 'ACCEPTED' ? 'Joined' : 'Join group', 'btn',
            function (b) { respond('accept', b); });
        accept.disabled = g.myResponse === 'ACCEPTED';
        var decline = actionButton(g.myResponse === 'DECLINED' ? 'Declined' : 'Decline', 'btn btn-secondary',
            function (b) { respond('decline', b); });
        decline.disabled = g.myResponse === 'DECLINED';
        actionsEl.appendChild(accept);
        actionsEl.appendChild(decline);
    }

    function renderMembers(g) {
        membersEl.textContent = '';
        (g.members || []).forEach(function (m, index) {
            var item = el('li', 'member');
            var avatar = el('span', 'avatar', initial(m.name));
            avatar.setAttribute('aria-hidden', 'true');
            item.appendChild(avatar);
            var info = el('div', 'member-info');
            var name = m.name + (m.you ? ' (you)' : '') + (index === 0 ? ' · organizer' : '');
            info.appendChild(el('strong', null, name));
            if (m.email) { info.appendChild(el('span', 'muted', m.email)); }
            item.appendChild(info);
            item.appendChild(index === 0 ? badge('confirmed', 'check-circle', 'Organizer') : responseBadge(m.response));
            membersEl.appendChild(item);
        });
    }

    function render() {
        var g = group;
        var start = new Date(g.startsAt);
        var end = new Date(g.endsAt);
        document.title = 'Group at ' + g.restaurantName + ' – GatherSeat';
        titleEl.textContent = g.restaurantName;
        badgeEl.textContent = '';
        badgeEl.appendChild(statusBadge(g));

        detailsEl.textContent = '';
        detailsEl.appendChild(detail('calendar', longDateFormat.format(start)));
        detailsEl.appendChild(detail('clock', timeFormat.format(start) + ' - ' + timeFormat.format(end)));
        detailsEl.appendChild(detail('users', g.guests + ' invited'));
        detailsEl.appendChild(detail('pin', g.city));
        detailsEl.appendChild(detail('user', g.organizer ? 'You organized this' : 'Organized by ' + g.organizerName));

        ledeEl.textContent = g.organizer ? 'You invited friends. Confirm once they have answered.' : 'You are invited to a group booking.';
        explainerEl.textContent = explainer(g);
        renderActions(g);
        renderMembers(g);
        tick();
        skeletonEl.hidden = true;
        missingEl.hidden = true;
        pageEl.hidden = false;
    }

    // ---- the countdown (the database counts the seconds; we only subtract the time since the data arrived) ----

    function tick() {
        if (!group || group.status !== 'PENDING') {
            timerEl.hidden = true;
            return;
        }
        var left = Math.max(0, group.secondsLeft - Math.floor((Date.now() - loadedAt) / 1000));
        var minutes = Math.floor(left / 60);
        var seconds = String(left % 60).padStart(2, '0');
        timerTextEl.textContent = left > 0 ? 'Table held for ' + minutes + ':' + seconds : 'Hold ended, updating...';
        timerEl.hidden = false;
        // At zero the hold has ended: ask the server what happened, but not on every render or every second.
        if (left === 0 && Date.now() - loadedAt > 2000) { load(); }
    }

    // ---- loading ----

    function schedule() {
        clearTimeout(pollTimer);
        // Keep looking while the group can still change (answers arrive, the deadline passes).
        if (group && group.status === 'PENDING') { pollTimer = setTimeout(load, POLL_MS); }
    }

    function load() {
        if (busy) { return Promise.resolve(); }
        return GS.api('/api/groups/' + encodeURIComponent(groupId))
            .then(function (body) {
                var changed = !group || group.status !== body.data.status;
                group = body.data;
                loadedAt = Date.now();
                showStatus('', false);
                render();
                if (changed && body.data.status !== 'PENDING') { clearInterval(tickTimer); }
            })
            .catch(function (error) {
                if (error.status === 404) {
                    skeletonEl.hidden = true;
                    pageEl.hidden = true;
                    missingEl.hidden = false;
                    group = null;
                    return;
                }
                skeletonEl.hidden = true;
                showStatus(error.message, true);
            })
            .then(schedule);
    }

    // ---- actions ----

    function run(name, path, body, button, doneMessage) {
        busy = true;
        button.classList.add('is-loading');
        button.disabled = true;
        // The same token on a retry repeats the request; a definite answer drops it.
        var token = tokens[name] || (tokens[name] = newToken());
        body.requestId = token;
        return GS.api('/api/groups/' + encodeURIComponent(groupId) + path, { method: 'POST', body: body })
            .then(function (response) {
                if (response.data && response.data.outcome === 'UNKNOWN') {
                    showNotice(response.message, 'warning');       // keep the token: a second click is a retry
                } else {
                    delete tokens[name];
                    showNotice(response.message || doneMessage, 'success');
                }
            })
            .catch(function (error) {
                if (error.status && error.status !== 503) { delete tokens[name]; }   // refused or invalid: definite
                showNotice(error.message, 'error');
            })
            .then(function () {
                busy = false;
                button.classList.remove('is-loading');
                button.disabled = false;      // render() replaces the buttons; this covers a failed reload
                return load();
            });
    }

    function respond(answer, button) {
        return run('respond-' + answer, '/respond', { response: answer }, button, 'Answer saved.');
    }

    function confirmGroup(button) {
        var g = group;
        GSUI.confirm({
            title: 'Confirm this group booking?',
            message: 'The booking will be for the ' + g.acceptedCount + ' who joined (of ' + g.guests +
                ' invited). Anyone who has not answered is left out.',
            confirmText: 'Confirm booking',
            cancelText: 'Not yet'
        }).then(function (ok) {
            if (ok) { return run('confirm', '/confirm', {}, button, 'Group booking confirmed.'); }
        });
    }

    function cancelGroup(button) {
        GSUI.confirm({
            title: 'Cancel this group?',
            message: 'The table is released and your friends are told the group is off.',
            confirmText: 'Cancel group',
            cancelText: 'Keep group',
            danger: true
        }).then(function (ok) {
            if (ok) { return run('cancel', '/cancel', {}, button, 'Group cancelled.'); }
        });
    }

    // ---- start ----

    if (!/^\d{1,18}$/.test(groupId || '')) {
        skeletonEl.hidden = true;
        missingEl.hidden = false;
        return;
    }
    tickTimer = setInterval(tick, 1000);
    load();
    if (typeof GSEvents !== 'undefined') { GSEvents.connect(); }
});
