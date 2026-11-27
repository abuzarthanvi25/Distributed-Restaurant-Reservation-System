/* =========================================
   My bookings page: lists the signed-in customer's own reservations
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var statusEl = document.getElementById('bookings-status');
    var tableEl = document.getElementById('bookings-table');
    var bodyEl = document.getElementById('bookings-body');

    var dateFormat = new Intl.DateTimeFormat('en-GB', {
        weekday: 'short', day: 'numeric', month: 'short', year: 'numeric'
    });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

    function showMessage(text, isError) {
        statusEl.textContent = text;
        statusEl.className = isError ? 'form-error' : 'muted';
        statusEl.hidden = false;
        if (isError) {
            statusEl.setAttribute('role', 'alert');
        } else {
            statusEl.removeAttribute('role');
        }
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

    function render(bookings) {
        bodyEl.textContent = '';
        if (bookings.length === 0) {
            tableEl.hidden = true;
            showMessage('You have no bookings yet.', false);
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
            bodyEl.appendChild(tr);
        });
        statusEl.hidden = true;
        tableEl.hidden = false;
    }

    showMessage('Loading your bookings...', false);
    GS.api('/api/my-bookings')
        .then(function (body) { render(body.data || []); })
        .catch(function (error) {
            tableEl.hidden = true;
            showMessage(error.message, true);
        });
});
