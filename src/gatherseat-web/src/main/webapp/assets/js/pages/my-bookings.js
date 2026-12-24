/* =========================================
   My bookings: lists the signed-in customer's own reservations and confirmed shared group bookings
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var statusEl = document.getElementById('bookings-status');
    var emptyEl = document.getElementById('bookings-empty');
    var noticeEl = document.getElementById('bookings-notice');
    var listEl = document.getElementById('bookings-list');
    var skeletonEl = document.getElementById('bookings-skeleton');
    var tabs = Array.prototype.slice.call(document.querySelectorAll('.tab'));

    // One retry token per booking while the outcome of a cancel is unknown, so retrying reuses the request.
    var pendingTokens = {};
    var all = [];
    var activeTab = 'upcoming';

    var monthFormat = new Intl.DateTimeFormat('en-GB', { month: 'short' });
    var dayFormat = new Intl.DateTimeFormat('en-GB', { day: 'numeric' });
    var longDateFormat = new Intl.DateTimeFormat('en-GB', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
    }

    function icon(name) { return GSUI.icon(name); }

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

    function newToken() {
        if (window.crypto && window.crypto.randomUUID) {
            return window.crypto.randomUUID();
        }
        var bytes = new Uint8Array(16);
        window.crypto.getRandomValues(bytes);
        return Array.prototype.map.call(bytes, function (b) {
            return ('0' + b.toString(16)).slice(-2);
        }).join('');
    }

    // ---- grouping ----

    function isUpcoming(b) {
        return b.status === 'CONFIRMED' && new Date(b.endsAt).getTime() > Date.now();
    }

    function isShared(b) {
        return Boolean(b.shared || b.owned === false);
    }

    function canCancel(b) {
        return isUpcoming(b) && !isShared(b) && b.canCancel !== false;
    }

    function groups() {
        var upcoming = all.filter(isUpcoming).sort(function (a, b) { return new Date(a.startsAt) - new Date(b.startsAt); });
        var past = all.filter(function (b) { return !isUpcoming(b); })
            .sort(function (a, b) { return new Date(b.startsAt) - new Date(a.startsAt); });
        return { upcoming: upcoming, past: past };
    }

    // ---- rendering ----

    function badge(b) {
        var past = b.status === 'CONFIRMED' && !isUpcoming(b);
        var kind = past ? 'past' : String(b.status).toLowerCase();
        var label = past ? 'Completed' : b.status.charAt(0) + b.status.slice(1).toLowerCase();
        var node = el('span', 'badge status-' + kind);
        node.appendChild(icon(b.status === 'CANCELLED' ? 'x-circle' : 'check-circle'));
        node.appendChild(document.createTextNode(label));
        return node;
    }

    function sharedBadge() {
        var node = el('span', 'badge status-shared');
        node.appendChild(icon('users'));
        node.appendChild(document.createTextNode('Shared group'));
        return node;
    }

    function detail(iconName, text) {
        var span = el('span');
        span.appendChild(icon(iconName));
        span.appendChild(document.createTextNode(text));
        return span;
    }

    function card(b) {
        var start = new Date(b.startsAt);
        var end = new Date(b.endsAt);
        var shared = isShared(b);
        var item = el('li', 'card booking' + (isUpcoming(b) ? '' : ' is-inactive'));

        var date = el('div', 'booking-date');
        date.setAttribute('aria-hidden', 'true');
        date.appendChild(el('span', 'm', monthFormat.format(start)));
        date.appendChild(el('span', 'd', dayFormat.format(start)));
        item.appendChild(date);

        var info = el('div', 'booking-info');
        info.appendChild(el('h3', null, b.restaurantName));
        var details = el('div', 'booking-details');
        details.appendChild(detail('calendar', longDateFormat.format(start)));
        details.appendChild(detail('clock', timeFormat.format(start) + ' - ' + timeFormat.format(end)));
        details.appendChild(detail('users', b.guests + (b.guests === 1 ? ' guest' : ' guests')));
        details.appendChild(detail('pin', b.city));
        if (shared) {
            details.appendChild(detail('user', b.organizerName
                ? 'Organized by ' + b.organizerName
                : 'Shared group booking'));
        } else if (b.groupId) {
            details.appendChild(detail('user', 'Group booking \u00b7 You organize'));
        }
        if (b.table && typeof GSFloor !== 'undefined') {
            details.appendChild(detail('layout', GSFloor.tableText(b.table)));
        }
        info.appendChild(details);
        item.appendChild(info);

        var actions = el('div', 'booking-actions');
        actions.appendChild(badge(b));
        if (shared) {
            actions.appendChild(sharedBadge());
        }
        if (b.groupId) {
            var groupLink = el('a', 'btn btn-secondary btn-small', 'View group');
            groupLink.href = GS.ctx + '/group.jsp?id=' + encodeURIComponent(b.groupId);
            groupLink.setAttribute('aria-label', 'View group booking at ' + b.restaurantName + ' on ' + longDateFormat.format(start));
            actions.appendChild(groupLink);
        }
        if (isUpcoming(b) && b.table && typeof GSFloor !== 'undefined') {
            var see = el('button', 'btn btn-secondary btn-small', 'See the table');
            see.type = 'button';
            see.setAttribute('aria-label', 'See your table at ' + b.restaurantName + ' on ' + longDateFormat.format(start));
            see.addEventListener('click', function () { showTable(b); });
            actions.appendChild(see);
        }
        if (canCancel(b)) {
            var button = el('button', 'btn btn-danger btn-small', 'Cancel booking');
            button.type = 'button';
            button.setAttribute('aria-label', 'Cancel booking at ' + b.restaurantName + ' on ' + longDateFormat.format(start));
            button.addEventListener('click', function () { cancel(b, button); });
            actions.appendChild(button);
        }
        item.appendChild(actions);
        return item;
    }

    // Read-only map of the restaurant at that time, with the booked table pointed out.
    function showTable(b) {
        var start = new Date(b.startsAt);
        var end = new Date(b.endsAt);
        GSFloor.showTable({
            restaurantId: b.restaurantId,
            slotId: b.slotId,
            guests: b.guests,
            tableId: b.table.id,
            title: 'Your table',
            label: b.restaurantName + ' \u00b7 ' + longDateFormat.format(start) + ' \u00b7 '
                + timeFormat.format(start) + ' - ' + timeFormat.format(end)
        });
    }

    function render() {
        var g = groups();
        document.getElementById('count-upcoming').textContent = String(g.upcoming.length);
        document.getElementById('count-past').textContent = String(g.past.length);
        var shown = g[activeTab];

        listEl.textContent = '';
        shown.forEach(function (b) { listEl.appendChild(card(b)); });
        listEl.hidden = shown.length === 0;
        listEl.setAttribute('aria-labelledby', 'tab-' + activeTab);
        emptyEl.hidden = shown.length !== 0;
        if (shown.length === 0) {
            var upcoming = activeTab === 'upcoming';
            document.getElementById('empty-title').textContent = upcoming ? 'No upcoming bookings' : 'Nothing here yet';
            document.getElementById('empty-text').textContent = upcoming
                ? 'Find a table and it will show up here.'
                : 'Completed and cancelled bookings will be listed here.';
        }
    }

    function selectTab(name, focus) {
        activeTab = name;
        tabs.forEach(function (tab) {
            var on = tab.getAttribute('data-tab') === name;
            tab.setAttribute('aria-selected', String(on));
            tab.tabIndex = on ? 0 : -1;
            if (on && focus) { tab.focus(); }
        });
        render();
    }

    tabs.forEach(function (tab, index) {
        tab.addEventListener('click', function () { selectTab(tab.getAttribute('data-tab'), false); });
        tab.addEventListener('keydown', function (e) {
            if (e.key !== 'ArrowRight' && e.key !== 'ArrowLeft') { return; }
            var next = tabs[(index + (e.key === 'ArrowRight' ? 1 : tabs.length - 1)) % tabs.length];
            selectTab(next.getAttribute('data-tab'), true);
        });
    });

    function load() {
        return GS.api('/api/my-bookings')
            .then(function (body) {
                all = body.data || [];
                showStatus('', false);
                skeletonEl.hidden = true;
                render();
            })
            .catch(function (error) {
                skeletonEl.hidden = true;
                listEl.hidden = true;
                emptyEl.hidden = true;
                showStatus(error.message, true);
            });
    }

    function cancel(booking, button) {
        var start = new Date(booking.startsAt);
        GSUI.confirm({
            title: 'Cancel this booking?',
            message: booking.restaurantName + ', ' + longDateFormat.format(start) + ' at ' + timeFormat.format(start) +
                '. The table will be released for other guests.',
            confirmText: 'Cancel booking',
            cancelText: 'Keep booking',
            danger: true
        }).then(function (confirmed) {
            if (!confirmed) { return; }
            button.classList.add('is-loading');
            button.disabled = true;

            var token = pendingTokens[booking.id] || (pendingTokens[booking.id] = newToken());
            return GS.api('/api/bookings/' + booking.id + '/cancel', { method: 'POST', body: { requestId: token } })
                .then(function (body) {
                    var outcome = body.data && body.data.outcome;
                    if (outcome === 'UNKNOWN') {
                        // Keep the token: a second click is a retry of the same request.
                        showNotice(body.message, 'warning');
                    } else {
                        delete pendingTokens[booking.id];
                        showNotice(body.message, 'success');
                    }
                })
                .catch(function (error) {
                    // 409: refused, 404: not found. Both are definite, so a new attempt gets a new token.
                    // 503 / network failure: the command was not delivered, a new token is safe too.
                    delete pendingTokens[booking.id];
                    showNotice(error.message, 'error');
                })
                .then(load);
        });
    }

    load();
});
