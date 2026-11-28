/* =========================================
   Find a table: search availability, pick a time, confirm the booking
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var form = document.getElementById('search-form');
    var dateInput = document.getElementById('search-date');
    var guestsInput = document.getElementById('search-guests');
    var noticeEl = document.getElementById('booking-notice');
    var statusEl = document.getElementById('search-status');
    var resultsEl = document.getElementById('results');
    var panel = document.getElementById('confirm-panel');
    var confirmButton = document.getElementById('confirm-button');
    var backButton = document.getElementById('confirm-back');

    var MAX_GUESTS = 20;

    var dateFormat = new Intl.DateTimeFormat('en-GB', {
        weekday: 'long', day: 'numeric', month: 'long', year: 'numeric'
    });
    var timeFormat = new Intl.DateTimeFormat('en-GB', { hour: '2-digit', minute: '2-digit' });

    // The words shown on a slot button. Colour is never the only signal.
    var STATE_LABEL = {
        OPEN: 'Available',
        FULL: 'Full',
        TOO_LARGE: 'Too many guests',
        YOURS: 'Your booking',
        BUSY: 'Conflicts with your booking'
    };

    var lastSearch = { date: '', guests: 2 };   // what the results on screen are for
    var selection = null;                        // the slot in the confirm panel
    var token = null;                            // retry token of the booking in progress
    var tokenKey = null;                         // which selection the token belongs to

    // ---- small helpers ----

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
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

    function showStatus(text, isError) {
        statusEl.textContent = text;
        statusEl.className = isError ? 'form-error' : 'muted';
        if (isError) { statusEl.setAttribute('role', 'alert'); } else { statusEl.removeAttribute('role'); }
        statusEl.hidden = !text;
    }

    /** kind: success | warning | error. A link can follow the text, for example to My bookings. */
    function showNotice(text, kind, linkHref, linkText) {
        noticeEl.textContent = text;
        noticeEl.className = 'notice notice-' + kind;
        if (linkHref) {
            noticeEl.appendChild(document.createTextNode(' '));
            var link = el('a', null, linkText);
            link.href = GS.ctx + linkHref;
            noticeEl.appendChild(link);
        }
        noticeEl.hidden = false;
    }

    function hideNotice() {
        noticeEl.hidden = true;
        noticeEl.textContent = '';
    }

    function slotKey(restaurantId, slotId, guests) {
        return restaurantId + '|' + slotId + '|' + guests;
    }

    // ---- search and results ----

    function parseGuests() {
        var value = guestsInput.value.trim();
        if (!/^\d+$/.test(value) || Number(value) < 1 || Number(value) > MAX_GUESTS) {
            return null;
        }
        return Number(value);
    }

    function search(date, guests) {
        var query = '?guests=' + encodeURIComponent(guests) + (date ? '&date=' + encodeURIComponent(date) : '');
        showStatus('Looking for tables...', false);
        return GS.api('/api/availability' + query)
            .then(function (body) { render(body.data); })
            .catch(function (error) {
                resultsEl.textContent = '';
                showStatus(error.message, true);
            });
    }

    function render(data) {
        lastSearch = { date: data.date, guests: data.guests };
        dateInput.value = data.date;
        guestsInput.value = data.guests;
        resultsEl.textContent = '';
        showStatus(data.restaurants.length === 0 ? 'There are no restaurants yet.' : '', false);

        data.restaurants.forEach(function (restaurant) {
            var card = el('section', 'card restaurant');
            card.appendChild(el('h2', null, restaurant.name));
            card.appendChild(el('p', 'muted', restaurant.city + ' · tables seat up to ' + restaurant.maxGuests));

            if (restaurant.slots.length === 0) {
                card.appendChild(el('p', 'muted', 'No time slots on this day.'));
            } else {
                var list = el('ul', 'slots');
                restaurant.slots.forEach(function (slot) {
                    var item = el('li');
                    item.appendChild(slotButton(restaurant, slot, data.guests));
                    list.appendChild(item);
                });
                card.appendChild(list);
            }
            resultsEl.appendChild(card);
        });
    }

    function timeRange(slot) {
        return timeFormat.format(new Date(slot.startsAt)) + ' - ' + timeFormat.format(new Date(slot.endsAt));
    }

    function slotButton(restaurant, slot, guests) {
        var label = STATE_LABEL[slot.state] || slot.state;
        var button = el('button', 'slot slot-' + slot.state.toLowerCase());
        button.type = 'button';
        button.appendChild(el('span', 'slot-time', timeRange(slot)));
        button.appendChild(el('span', 'slot-state', label));
        button.setAttribute('aria-label', restaurant.name + ', ' + timeRange(slot) + ', ' + label);
        if (slot.state === 'OPEN') {
            button.addEventListener('click', function () { openConfirm(restaurant, slot, guests); });
        } else {
            button.disabled = true;
        }
        return button;
    }

    // ---- confirm panel ----

    function openConfirm(restaurant, slot, guests) {
        selection = {
            restaurantId: restaurant.id,
            slotId: slot.slotId,
            guests: guests,
            restaurant: restaurant.name + ', ' + restaurant.city,
            date: dateFormat.format(new Date(slot.startsAt)),
            time: timeRange(slot)
        };
        // A new selection gets a new retry token. The same selection keeps its token, so asking again
        // after an unknown outcome repeats the same request instead of making a second booking.
        var key = slotKey(restaurant.id, slot.slotId, guests);
        if (key !== tokenKey) {
            token = newToken();
            tokenKey = key;
        }
        document.getElementById('confirm-restaurant').textContent = selection.restaurant;
        document.getElementById('confirm-date').textContent = selection.date;
        document.getElementById('confirm-time').textContent = selection.time;
        document.getElementById('confirm-guests').textContent = String(guests);
        hideNotice();
        resetConfirmButton();
        panel.hidden = false;
        if (panel.scrollIntoView) { panel.scrollIntoView({ block: 'nearest' }); }
        confirmButton.focus();
    }

    function resetConfirmButton(text) {
        confirmButton.disabled = false;
        confirmButton.textContent = text || 'Confirm booking';
    }

    function closeConfirm() {
        panel.hidden = true;
        selection = null;
    }

    function dropToken() {
        token = null;
        tokenKey = null;
    }

    function confirmBooking() {
        if (!selection) { return; }
        var current = selection;
        confirmButton.disabled = true;
        confirmButton.textContent = 'Booking...';

        GS.api('/api/bookings', {
            method: 'POST',
            body: {
                restaurantId: current.restaurantId,
                slotId: current.slotId,
                guests: current.guests,
                requestId: token
            }
        }).then(function (body) {
            if (body.data && body.data.outcome === 'UNKNOWN') {
                // Neither confirmed nor refused. Keep the token: asking again returns the stored result.
                showNotice(body.message, 'warning');
                resetConfirmButton('Check again');
                return;
            }
            dropToken();
            closeConfirm();
            showNotice('Booking confirmed.', 'success', '/my-bookings.jsp', 'View my bookings');
            return search(lastSearch.date, lastSearch.guests);
        }).catch(function (error) {
            if (error.status === 409) {
                // Refused for a clear reason (no table, you are booked then, ...). Show it and refresh the times.
                dropToken();
                closeConfirm();
                showNotice(error.message, 'error');
                return search(lastSearch.date, lastSearch.guests);
            }
            if (error.status === 400) {
                dropToken();
                closeConfirm();
                showNotice(error.message, 'error');
                return;
            }
            // Not delivered (503) or no connection: nothing was booked, keep the panel so the customer can try again.
            showNotice(error.message, 'error');
            resetConfirmButton('Try again');
        });
    }

    // ---- events ----

    form.addEventListener('submit', function (event) {
        event.preventDefault();
        var guests = parseGuests();
        if (!dateInput.value) {
            showStatus('Choose a date.', true);
            return;
        }
        if (guests === null) {
            showStatus('Guests must be a whole number from 1 to ' + MAX_GUESTS + '.', true);
            return;
        }
        closeConfirm();
        hideNotice();
        search(dateInput.value, guests);
    });

    confirmButton.addEventListener('click', confirmBooking);
    backButton.addEventListener('click', closeConfirm);

    // ---- start ----

    dateInput.min = new Date().toISOString().slice(0, 10);
    search('', 2);                       // the server picks the first day that has upcoming slots
    // GSEvents is a top-level const of gs-events.js, so it is not a property of window.
    if (typeof GSEvents !== 'undefined') { GSEvents.connect(); }
});
