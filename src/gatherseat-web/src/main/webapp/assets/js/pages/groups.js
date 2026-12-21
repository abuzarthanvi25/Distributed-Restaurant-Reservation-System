/* =========================================
   My groups: the customer's group bookings (organized or invited), linking to each group's page
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var statusEl = document.getElementById('groups-status');
    var emptyEl = document.getElementById('groups-empty');
    var listEl = document.getElementById('groups-list');
    var skeletonEl = document.getElementById('groups-skeleton');
    var tabs = Array.prototype.slice.call(document.querySelectorAll('.tab'));

    var all = [];
    var activeTab = 'open';
    var POLL_MS = 10000;

    var monthFormat = new Intl.DateTimeFormat('en-GB', { month: 'short' });
    var dayFormat = new Intl.DateTimeFormat('en-GB', { day: 'numeric' });
    var longDate = new Intl.DateTimeFormat('en-GB', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

    var STATUS_LABEL = { PENDING: 'Waiting for answers', CONFIRMED: 'Confirmed', CANCELLED: 'Cancelled', EXPIRED: 'Expired' };

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
    }

    function icon(name) { return GSUI.icon(name); }

    function showStatus(text) {
        statusEl.textContent = text;
        statusEl.className = 'form-error';
        statusEl.setAttribute('role', 'alert');
        statusEl.hidden = !text;
    }

    function needsAnswer(g) { return g.status === 'PENDING' && !g.organizer && g.myResponse === 'INVITED'; }

    function split() {
        var open = all.filter(function (g) { return g.status === 'PENDING'; })
            .sort(function (a, b) {
                return (needsAnswer(b) - needsAnswer(a)) || (new Date(a.startsAt) - new Date(b.startsAt));
            });
        var closed = all.filter(function (g) { return g.status !== 'PENDING'; })
            .sort(function (a, b) { return new Date(b.startsAt) - new Date(a.startsAt); });
        return { open: open, closed: closed };
    }

    function detail(iconName, text) {
        var span = el('span');
        span.appendChild(icon(iconName));
        span.appendChild(document.createTextNode(text));
        return span;
    }

    function card(g) {
        var start = new Date(g.startsAt);
        var end = new Date(g.endsAt);
        var item = el('li', 'card booking' + (g.status === 'PENDING' ? '' : ' is-inactive'));

        var date = el('div', 'booking-date');
        date.setAttribute('aria-hidden', 'true');
        date.appendChild(el('span', 'm', monthFormat.format(start)));
        date.appendChild(el('span', 'd', dayFormat.format(start)));
        item.appendChild(date);

        var info = el('div', 'booking-info');
        info.appendChild(el('h3', null, g.restaurantName));
        var details = el('div', 'booking-details');
        details.appendChild(detail('calendar', longDate.format(start)));
        details.appendChild(detail('clock', timeFormat.format(start) + ' - ' + timeFormat.format(end)));
        details.appendChild(detail('users', g.acceptedCount + ' of ' + g.guests + ' accepted'));
        details.appendChild(detail('user', g.organizer ? 'You organize' : 'Invited by ' + g.organizerName));
        if (g.table && typeof GSFloor !== 'undefined') {
            details.appendChild(detail('layout', GSFloor.tableText(g.table)));
        }
        info.appendChild(details);
        item.appendChild(info);

        var actions = el('div', 'booking-actions');
        var badge = el('span', 'badge status-' + g.status.toLowerCase());
        badge.appendChild(icon(g.status === 'CONFIRMED' ? 'check-circle' : g.status === 'PENDING' ? 'clock' : 'x-circle'));
        badge.appendChild(document.createTextNode(needsAnswer(g) ? 'Needs your answer' : (STATUS_LABEL[g.status] || g.status)));
        actions.appendChild(badge);
        var link = el('a', 'btn btn-small' + (needsAnswer(g) ? '' : ' btn-secondary'), needsAnswer(g) ? 'Answer' : 'Open');
        link.href = GS.ctx + '/group.jsp?id=' + encodeURIComponent(g.id);
        link.setAttribute('aria-label', 'Open group at ' + g.restaurantName + ' on ' + longDate.format(start));
        actions.appendChild(link);
        item.appendChild(actions);
        return item;
    }

    function render() {
        var groups = split();
        document.getElementById('count-open').textContent = String(groups.open.length);
        document.getElementById('count-closed').textContent = String(groups.closed.length);
        var shown = groups[activeTab];

        listEl.textContent = '';
        shown.forEach(function (g) { listEl.appendChild(card(g)); });
        listEl.hidden = shown.length === 0;
        listEl.setAttribute('aria-labelledby', 'tab-' + activeTab);
        emptyEl.hidden = shown.length !== 0;
        if (shown.length === 0) {
            var open = activeTab === 'open';
            document.getElementById('empty-title').textContent = open ? 'No open groups' : 'Nothing here yet';
            document.getElementById('empty-text').textContent = open
                ? 'Pick a time, choose "Book for a group" and invite your friends by email.'
                : 'Confirmed, cancelled and expired groups will be listed here.';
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
        return GS.api('/api/groups')
            .then(function (body) {
                all = body.data || [];
                showStatus('');
                skeletonEl.hidden = true;
                render();
            })
            .catch(function (error) {
                skeletonEl.hidden = true;
                if (!all.length) { listEl.hidden = true; emptyEl.hidden = true; }
                showStatus(error.message);
            });
    }

    // New invitations and answers arrive without a push channel yet, so look again now and then.
    setInterval(function () { if (!document.hidden) { load(); } }, POLL_MS);
    document.addEventListener('visibilitychange', function () { if (!document.hidden) { load(); } });

    // Live updates: any group change may affect the list, so fetch it again (polling stays as a fallback).
    var refetchTimer = null;
    function refetchSoon() {
        clearTimeout(refetchTimer);
        refetchTimer = setTimeout(load, 300);
    }
    if (typeof GSEvents !== 'undefined') {
        GSEvents.on('group_changed', refetchSoon);
        GSEvents.on('reconnected', refetchSoon);
    }

    load();
});
