/* =========================================
   Find a table: search availability, pick a time, confirm the booking
========================================= */

document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    var form = document.getElementById('search-form');
    var dateInput = document.getElementById('search-date');
    var guestsInput = document.getElementById('search-guests');
    var searchButton = document.getElementById('search-button');
    var noticeEl = document.getElementById('booking-notice');
    var statusEl = document.getElementById('search-status');
    var resultsEl = document.getElementById('results');
    var panel = document.getElementById('confirm-panel');
    var summaryEmpty = document.getElementById('summary-empty');
    var summaryBody = document.getElementById('summary-body');
    var backdrop = document.getElementById('sheet-backdrop');
    var confirmButton = document.getElementById('confirm-button');
    var backButton = document.getElementById('confirm-back');

    var MAX_GUESTS = 20;
    var EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

    var groupToggle = document.getElementById('group-toggle');
    var groupFields = document.getElementById('group-fields');
    var inviteeInput = document.getElementById('invitee-input');
    var inviteeError = document.getElementById('invitee-error');
    var inviteeList = document.getElementById('invitee-list');
    var inviteeAdd = document.getElementById('invitee-add');
    var nextStepText = document.getElementById('next-step-text');
    var invitees = [];                            // lower-cased emails of the friends to invite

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
    var selection = null;                        // the slot in the summary panel
    var selectedButton = null;
    var token = null;                            // retry token of the booking in progress
    var tokenKey = null;                         // which selection the token belongs to

    // ---- small helpers ----

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
    }

    function icon(name) { return GSUI.icon(name); }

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

    function localIso(date) {
        var m = String(date.getMonth() + 1).padStart(2, '0');
        var d = String(date.getDate()).padStart(2, '0');
        return date.getFullYear() + '-' + m + '-' + d;
    }

    function addDays(iso, days) {
        var parts = iso.split('-').map(Number);
        var date = new Date(parts[0], parts[1] - 1, parts[2] + days);
        return localIso(date);
    }

    function showStatus(text, isError) {
        statusEl.textContent = text;
        statusEl.className = isError ? 'form-error' : 'muted';
        if (isError) { statusEl.setAttribute('role', 'alert'); } else { statusEl.removeAttribute('role'); }
        statusEl.hidden = !text;
    }

    /** kind: success | warning | error. A link can follow the text, for example to My bookings. */
    function showNotice(text, kind, linkHref, linkText) {
        noticeEl.textContent = '';
        noticeEl.className = 'notice notice-' + kind;
        noticeEl.appendChild(icon(kind === 'success' ? 'check-circle' : 'alert'));
        var body = el('span', null, text);
        if (linkHref) {
            body.appendChild(document.createTextNode(' '));
            var link = el('a', null, linkText);
            link.href = GS.ctx + linkHref;
            body.appendChild(link);
        }
        noticeEl.appendChild(body);
        noticeEl.hidden = false;
    }

    function hideNotice() {
        noticeEl.hidden = true;
        noticeEl.textContent = '';
    }

    function slotKey(restaurantId, slotId, guests) {
        return restaurantId + '|' + slotId + '|' + guests;
    }

    // ---- group mode: invite friends by email and hold the table for all of them ----

    function groupMode() { return groupToggle.checked; }

    function currentKey() {
        if (!selection) { return null; }
        // The chosen table is part of the request: another table is another request with its own token.
        var table = '|t' + (chosenTable() === null ? '' : chosenTable());
        return (groupMode()
            ? 'group|' + selection.restaurantId + '|' + selection.slotId + '|' + invitees.slice().sort().join(',')
            : slotKey(selection.restaurantId, selection.slotId, selection.guests)) + table;
    }

    function chosenTable() {
        return typeof GSFloor === 'undefined' ? null : GSFloor.chosenTable();
    }

    /** The chosen table was taken meanwhile, or cannot seat the party: keep the panel open so another can be picked. */
    function tableRefusal(error) {
        var code = error.data && error.data.outcome;
        if (error.status !== 409 || (code !== 'TABLE_TAKEN' && code !== 'TABLE_UNSUITABLE')) { return false; }
        dropToken();
        if (typeof GSFloor !== 'undefined') { GSFloor.tableRefused(error.message); }
        resetConfirmButton();
        return true;
    }

    /** One token per distinct request. A changed invitee list is a different request and gets a new token. */
    function refreshToken() {
        var key = currentKey();
        if (key !== tokenKey) {
            token = newToken();
            tokenKey = key;
        }
    }

    function showInviteeError(text) {
        inviteeError.textContent = text;
        inviteeError.hidden = !text;
        inviteeInput.setAttribute('aria-invalid', text ? 'true' : 'false');
    }

    function renderInvitees() {
        inviteeList.textContent = '';
        invitees.forEach(function (email) {
            var item = el('li', 'chip-tag');
            item.appendChild(el('span', null, email));
            var remove = el('button', 'chip-remove', '\u00d7');
            remove.type = 'button';
            remove.setAttribute('aria-label', 'Remove ' + email);
            remove.addEventListener('click', function () {
                invitees = invitees.filter(function (e) { return e !== email; });
                renderInvitees();
            });
            item.appendChild(remove);
            inviteeList.appendChild(item);
        });
        if (selection) {
            document.getElementById('confirm-guests').textContent = String(groupMode() ? invitees.length + 1 : selection.guests);
            showFloorSoon();
        }
        refreshToken();
    }

    function addInvitee() {
        var raw = inviteeInput.value.trim().toLowerCase();
        if (!raw) { return true; }
        if (!EMAIL.test(raw) || raw.length > 255) { showInviteeError('"' + raw + '" is not a valid email address.'); return false; }
        if (invitees.indexOf(raw) !== -1) { showInviteeError('You already added ' + raw + '.'); return false; }
        if (invitees.length >= MAX_GUESTS - 1) { showInviteeError('You can invite up to ' + (MAX_GUESTS - 1) + ' people.'); return false; }
        invitees.push(raw);
        inviteeInput.value = '';
        showInviteeError('');
        renderInvitees();
        return true;
    }

    function applyMode() {
        var on = groupMode();
        groupFields.hidden = !on;
        confirmButton.textContent = on ? 'Hold table for group' : 'Confirm booking';
        nextStepText.textContent = on
            ? 'The table is held for 15 minutes while your friends answer. It is booked when everyone accepts.'
            : 'Your table is held as soon as you confirm. You can cancel any time from My bookings.';
        document.getElementById('confirm-title').lastChild.textContent = on ? ' Group booking' : ' Confirm booking';
        showInviteeError('');
        renderInvitees();
    }

    function setBusy(busy) {
        resultsEl.setAttribute('aria-busy', String(busy));
        searchButton.classList.toggle('is-loading', busy);
        searchButton.disabled = busy;
    }

    // ---- search and results ----

    function parseGuests() {
        var value = guestsInput.value.trim();
        if (!/^\d+$/.test(value) || Number(value) < 1 || Number(value) > MAX_GUESTS) {
            return null;
        }
        return Number(value);
    }

    function skeletons() {
        resultsEl.textContent = '';
        for (var i = 0; i < 2; i++) {
            var card = el('div', 'card restaurant');
            card.setAttribute('aria-hidden', 'true');
            var head = el('div', 'restaurant-head');
            head.appendChild(el('div', 'skeleton cover'));
            var lines = el('div', 'stack');
            lines.style.flex = '1';
            lines.appendChild(el('div', 'skeleton skeleton-line'));
            var short = el('div', 'skeleton skeleton-line');
            short.style.width = '40%';
            lines.appendChild(short);
            head.appendChild(lines);
            card.appendChild(head);
            var tall = el('div', 'skeleton');
            tall.style.height = '52px';
            card.appendChild(tall);
            resultsEl.appendChild(card);
        }
    }

    function search(date, guests) {
        var query = '?guests=' + encodeURIComponent(guests) + (date ? '&date=' + encodeURIComponent(date) : '');
        showStatus('', false);
        setBusy(true);
        skeletons();
        return GS.api('/api/availability' + query)
            .then(function (body) { render(body.data); })
            .catch(function (error) {
                resultsEl.textContent = '';
                showStatus(error.message, true);
            })
            .then(function () { setBusy(false); });
    }

    function initials(name) {
        var words = String(name).trim().split(/\s+/);
        return (words[0].charAt(0) + (words.length > 1 ? words[1].charAt(0) : '')).toUpperCase();
    }

    function hue(name) {
        var h = 0;
        for (var i = 0; i < name.length; i++) { h = (h * 31 + name.charCodeAt(i)) % 360; }
        return h;
    }

    function emptyState(title, text) {
        var box = el('div', 'card empty');
        var iconWrap = el('span', 'empty-icon');
        iconWrap.appendChild(icon('calendar'));
        box.appendChild(iconWrap);
        box.appendChild(el('h2', null, title));
        box.appendChild(el('p', null, text));
        return box;
    }

    function render(data) {
        lastSearch = { date: data.date, guests: data.guests };
        dateInput.value = data.date;
        guestsInput.value = data.guests;
        resultsEl.textContent = '';
        selectedButton = null;
        showStatus(data.restaurants.length === 0 ? '' : dateFormat.format(new Date(data.date + 'T12:00:00')) +
            ' · table for ' + data.guests, false);

        if (data.restaurants.length === 0) {
            resultsEl.appendChild(emptyState('No restaurants yet', 'Restaurants will appear here as soon as they join GatherSeat.'));
            return;
        }

        data.restaurants.forEach(function (restaurant) {
            var card = el('section', 'card restaurant');
            var head = el('div', 'restaurant-head');
            var cover = el('div', 'cover', initials(restaurant.name));
            cover.setAttribute('aria-hidden', 'true');
            var h = hue(restaurant.name);
            cover.style.background = 'linear-gradient(135deg, hsl(' + h + ' 55% 40%), hsl(' + ((h + 40) % 360) + ' 60% 30%))';
            head.appendChild(cover);

            var info = el('div');
            info.appendChild(el('h2', null, restaurant.name));
            var meta = el('div', 'restaurant-meta');
            var city = el('span');
            city.appendChild(icon('pin'));
            city.appendChild(document.createTextNode(restaurant.city));
            var seats = el('span');
            seats.appendChild(icon('users'));
            seats.appendChild(document.createTextNode('Tables seat up to ' + restaurant.maxGuests));
            meta.appendChild(city);
            meta.appendChild(seats);
            info.appendChild(meta);
            head.appendChild(info);
            card.appendChild(head);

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
        button.appendChild(el('span', 'slot-time', timeFormat.format(new Date(slot.startsAt))));
        button.appendChild(el('span', 'slot-state', label));
        button.title = timeRange(slot) + ' · ' + label;
        button.setAttribute('aria-label', restaurant.name + ', ' + timeRange(slot) + ', ' + label);
        if (slot.state === 'OPEN') {
            button.setAttribute('aria-pressed', 'false');
            button.addEventListener('click', function () { openConfirm(restaurant, slot, guests, button); });
        } else {
            button.disabled = true;
        }
        return button;
    }

    // ---- booking summary (side panel on desktop, bottom sheet on small screens) ----

    function openConfirm(restaurant, slot, guests, button) {
        selection = {
            restaurantId: restaurant.id,
            slotId: slot.slotId,
            guests: guests,
            restaurant: restaurant.name + ', ' + restaurant.city,
            date: dateFormat.format(new Date(slot.startsAt)),
            time: timeRange(slot)
        };
        if (selectedButton) { selectedButton.setAttribute('aria-pressed', 'false'); }
        selectedButton = button;
        button.setAttribute('aria-pressed', 'true');

        // A new selection gets a new retry token. The same selection keeps its token, so asking again
        // after an unknown outcome repeats the same request instead of making a second booking.
        refreshToken();
        document.getElementById('confirm-restaurant').textContent = selection.restaurant;
        document.getElementById('confirm-date').textContent = selection.date;
        document.getElementById('confirm-time').textContent = selection.time;
        document.getElementById('confirm-guests').textContent = String(guests);
        hideNotice();
        resetConfirmButton();
        document.getElementById('confirm-guests').textContent = String(groupMode() ? invitees.length + 1 : guests);
        showFloor();
        summaryEmpty.hidden = true;
        summaryBody.hidden = false;
        panel.classList.add('is-open');
        backdrop.hidden = false;
        confirmButton.focus();
    }

    // The table map for the selected time. The party is the invited friends plus you in group mode.
    function showFloor() {
        if (!selection || typeof GSFloor === 'undefined') { return; }
        var party = groupMode() && invitees.length > 0 ? invitees.length + 1 : selection.guests;
        GSFloor.track(selection.restaurantId, selection.slotId, party,
            selection.restaurant + ' \u00b7 ' + selection.date + ' \u00b7 ' + selection.time);
    }

    var floorTimer = null;
    function showFloorSoon() {
        if (!selection) { return; }
        clearTimeout(floorTimer);
        floorTimer = setTimeout(showFloor, 250);
    }

    function setConfirmLoading(loading) {
        confirmButton.classList.toggle('is-loading', loading);
        confirmButton.disabled = loading;
    }

    function resetConfirmButton(text) {
        setConfirmLoading(false);
        confirmButton.textContent = text || (groupMode() ? 'Hold table for group' : 'Confirm booking');
    }

    function closeConfirm() {
        var returnTo = selectedButton;
        clearTimeout(floorTimer);
        if (typeof GSFloor !== 'undefined') { GSFloor.clear(); }
        summaryBody.hidden = true;
        summaryEmpty.hidden = false;
        panel.classList.remove('is-open');
        backdrop.hidden = true;
        if (selectedButton) { selectedButton.setAttribute('aria-pressed', 'false'); }
        selectedButton = null;
        selection = null;
        if (returnTo && document.body.contains(returnTo)) { returnTo.focus(); }
    }

    function dropToken() {
        token = null;
        tokenKey = null;
    }

    function confirmGroup() {
        if (!addInvitee()) { return; }
        if (invitees.length === 0) { showInviteeError('Invite at least one person by email.'); return; }
        refreshToken();
        var current = selection;
        var sent = invitees.slice();
        setConfirmLoading(true);

        GS.api('/api/groups', {
            method: 'POST',
            body: {
                restaurantId: current.restaurantId, slotId: current.slotId, invitees: sent,
                tableId: chosenTable(), requestId: token
            }
        }).then(function (body) {
            var data = body.data || {};
            if (data.outcome === 'UNKNOWN') {
                // Neither confirmed nor refused. Keep the token: asking again returns the stored result.
                showNotice(body.message, 'warning');
                resetConfirmButton('Check again');
                return;
            }
            dropToken();
            window.location.href = GS.ctx + '/group.jsp?id=' + encodeURIComponent(data.groupId);
        }).catch(function (error) {
            if (tableRefusal(error)) { return; }
            if (error.status === 409 || error.status === 400) {
                // A clear refusal (no table, unknown email, you are booked then, ...). Keep the friends, refresh the times.
                dropToken();
                closeConfirm();
                showNotice(error.message, 'error');
                return error.status === 409 ? search(lastSearch.date, lastSearch.guests) : undefined;
            }
            showNotice(error.message, 'error');
            resetConfirmButton('Try again');
        });
    }

    function confirmBooking() {
        if (!selection) { return; }
        if (groupMode()) { confirmGroup(); return; }
        var current = selection;
        refreshToken();
        setConfirmLoading(true);

        GS.api('/api/bookings', {
            method: 'POST',
            body: {
                restaurantId: current.restaurantId,
                slotId: current.slotId,
                guests: current.guests,
                tableId: chosenTable(),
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
            // Name the table before closing the panel (closing forgets the map).
            var where = typeof GSFloor === 'undefined' ? null : GSFloor.describeTable(body.data && body.data.tableId);
            closeConfirm();
            GSUI.toast(where ? 'Booking confirmed: ' + where + '.' : 'Booking confirmed.', 'success',
                { href: '/my-bookings.jsp', text: 'View my bookings' });
            return search(lastSearch.date, lastSearch.guests);
        }).catch(function (error) {
            if (tableRefusal(error)) { return; }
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

    function submitSearch() {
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
    }

    form.addEventListener('submit', function (event) {
        event.preventDefault();
        submitSearch();
    });

    function shiftDay(delta) {
        var base = dateInput.value || localIso(new Date());
        var next = addDays(base, delta);
        if (next < dateInput.min) { return; }
        dateInput.value = next;
        submitSearch();
    }
    document.getElementById('day-prev').addEventListener('click', function () { shiftDay(-1); });
    document.getElementById('day-next').addEventListener('click', function () { shiftDay(1); });

    function shiftGuests(delta) {
        var current = parseGuests() || 2;
        guestsInput.value = Math.min(MAX_GUESTS, Math.max(1, current + delta));
    }
    document.getElementById('guests-minus').addEventListener('click', function () { shiftGuests(-1); });
    document.getElementById('guests-plus').addEventListener('click', function () { shiftGuests(1); });

    Array.prototype.forEach.call(document.querySelectorAll('.chip[data-offset]'), function (chip) {
        chip.addEventListener('click', function () {
            dateInput.value = addDays(localIso(new Date()), Number(chip.getAttribute('data-offset')));
            submitSearch();
        });
    });

    groupToggle.addEventListener('change', applyMode);
    inviteeAdd.addEventListener('click', addInvitee);
    inviteeInput.addEventListener('keydown', function (event) {
        if (event.key === 'Enter' || event.key === ',') { event.preventDefault(); addInvitee(); }
    });
    inviteeInput.addEventListener('input', function () { showInviteeError(''); });

    confirmButton.addEventListener('click', confirmBooking);
    backButton.addEventListener('click', closeConfirm);
    backdrop.addEventListener('click', closeConfirm);
    document.addEventListener('keydown', function (event) {
        if (event.key === 'Escape' && selection && !(typeof GSFloor !== 'undefined' && GSFloor.isOpen())) { closeConfirm(); }
    });

    // ---- start ----

    dateInput.min = localIso(new Date());
    search('', 2);                       // the server picks the first day that has upcoming slots
    // GSEvents is a top-level const of gs-events.js, so it is not a property of window.
    if (typeof GSEvents !== 'undefined') { GSEvents.connect(); }
});
