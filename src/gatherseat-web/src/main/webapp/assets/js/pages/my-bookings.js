/* =========================================
   My bookings page: lists the signed-in customer's own reservations and lets them cancel one
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var statusEl = document.getElementById('bookings-status');
    var emptyEl = document.getElementById('bookings-empty');
    var noticeEl = document.getElementById('bookings-notice');
    var tableEl = document.getElementById('bookings-table');
    var bodyEl = document.getElementById('bookings-body');

    // One retry token per booking while the outcome of a cancel is unknown, so retrying reuses the request.
    var pendingTokens = {};

    var dateFormat = new Intl.DateTimeFormat('en-GB', {
        weekday: 'short', day: 'numeric', month: 'short', year: 'numeric'
    });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

    function showStatus(text, isError) {
        statusEl.textContent = text;
        statusEl.className = isError ? 'form-error' : 'muted';
        statusEl.hidden = false;
        if (isError) {
            statusEl.setAttribute('role', 'alert');
        } else {
            statusEl.removeAttribute('role');
        }
    }

    /** kind: success | warning | error */
    function showNotice(text, kind) {
        noticeEl.textContent = text;
        noticeEl.className = 'notice notice-' + kind;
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

    function cell(text) {
        var td = document.createElement('td');
        td.textContent = text;
        return td;
    }

    function statusCell(status) {
        var td = document.createElement('td');
        var badge = document.createElement('span');
        badge.className = 'status status-' + String(status).toLowerCase();
        badge.textContent = status.charAt(0) + status.slice(1).toLowerCase();
        td.appendChild(badge);
        return td;
    }

    function actionCell(booking) {
        var td = document.createElement('td');
        if (booking.status === 'CONFIRMED') {
            var button = document.createElement('button');
            button.type = 'button';
            button.className = 'btn btn-small btn-danger';
            button.textContent = 'Cancel';
            button.setAttribute('aria-label', 'Cancel booking at ' + booking.restaurantName);
            button.addEventListener('click', function () { cancel(booking, button); });
            td.appendChild(button);
        }
        return td;
    }

    function render(bookings) {
        bodyEl.textContent = '';
        emptyEl.hidden = bookings.length !== 0;
        if (bookings.length === 0) {
            tableEl.hidden = true;
            statusEl.hidden = true;
            return;
        }
        bookings.forEach(function (b) {
            var start = new Date(b.startsAt);
            var end = new Date(b.endsAt);
            var tr = document.createElement('tr');
            tr.appendChild(cell(b.restaurantName + ', ' + b.city));
            tr.appendChild(cell(dateFormat.format(start)));
            tr.appendChild(cell(timeFormat.format(start) + ' - ' + timeFormat.format(end)));
            tr.appendChild(cell(String(b.guests)));
            tr.appendChild(statusCell(b.status));
            tr.appendChild(actionCell(b));
            bodyEl.appendChild(tr);
        });
        statusEl.hidden = true;
        tableEl.hidden = false;
    }

    function load() {
        return GS.api('/api/my-bookings')
            .then(function (body) { render(body.data || []); })
            .catch(function (error) {
                tableEl.hidden = true;
                showStatus(error.message, true);
            });
    }

    function cancel(booking, button) {
        var when = dateFormat.format(new Date(booking.startsAt)) + ', ' +
            timeFormat.format(new Date(booking.startsAt));
        if (!window.confirm('Cancel your booking at ' + booking.restaurantName + ' on ' + when + '?')) {
            return;
        }
        button.disabled = true;
        button.textContent = 'Cancelling...';

        var token = pendingTokens[booking.id] || (pendingTokens[booking.id] = newToken());
        GS.api('/api/bookings/' + booking.id + '/cancel', { method: 'POST', body: { requestId: token } })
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
    }

    showStatus('Loading your bookings...', false);
    load();
});
