/* =========================================
   GatherSeat - floor plan of a restaurant for one time slot
   The booking summary shows one line ("Assigned automatically: Table 2 ...") and a "Choose a table" button.
   The button opens a large dialog that draws the areas (main hall, terrace, ...) and tables from
   GET /api/floor, scaled to fit the screen. Display only for now: the server still assigns the table.
========================================= */

var GSFloor = (function () {
    'use strict';

    var MIN_CELL = 26;                   // px per grid cell: never smaller than this (the plan scrolls instead)
    var MAX_CELL = 54;                   // ... and never bigger than this
    var STATE_TEXT = { FREE: 'available', TOO_SMALL: 'too small for your party', TAKEN: 'taken', YOURS: 'yours' };
    var STATE_CLASS = { FREE: 'ft-free', TOO_SMALL: 'ft-small', TAKEN: 'ft-taken', YOURS: 'ft-yours' };
    var PLACEMENT_TEXT = {
        STANDARD: '', WINDOW: 'by the window', BOOTH: 'booth', BAR: 'at the bar', OUTDOOR: 'outdoors', PRIVATE: 'private'
    };

    var ui = null;                       // looked up once, when the page has the elements
    var ctx = null;                      // { restaurantId, slotId, guests, label }
    var plan = null;                     // last floor plan from the server
    var areaId = null;
    var chosen = null;                   // id of the table the customer tapped
    var request = 0;                     // lets a late reply for an older slot be ignored
    var observer = null;

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
    }

    function ready() {
        if (ui) { return true; }
        var dialog = document.getElementById('floor-dialog');
        if (!dialog) { return false; }
        ui = {
            dialog: dialog,
            sub: document.getElementById('floor-dialog-sub'),
            tabs: document.getElementById('floor-tabs'),
            scroll: document.getElementById('floor-scroll'),
            canvas: document.getElementById('floor-canvas'),
            detail: document.getElementById('floor-detail'),
            message: document.getElementById('floor-message'),
            hint: document.getElementById('floor-hint'),
            pickBox: document.getElementById('table-pick'),
            pickText: document.getElementById('table-pick-text'),
            openButton: document.getElementById('floor-open')
        };
        ui.openButton.addEventListener('click', open);
        document.getElementById('floor-close').addEventListener('click', close);
        document.getElementById('floor-done').addEventListener('click', close);
        // A click on the dark backdrop (the dialog element itself, outside its content) closes it.
        dialog.addEventListener('click', function (event) { if (event.target === dialog) { close(); } });
        if (window.ResizeObserver) {
            observer = new ResizeObserver(fit);
            observer.observe(ui.scroll);
        }
        window.addEventListener('resize', fit);
        return true;
    }

    // ---- helpers ----

    function seatsText(n) { return n + (n === 1 ? ' seat' : ' seats'); }

    function allTables() {
        var list = [];
        plan.areas.forEach(function (area) { list = list.concat(area.tables); });
        return list;
    }

    function find(id) {
        var all = allTables();
        for (var i = 0; i < all.length; i++) { if (all[i].id === id) { return all[i]; } }
        return null;
    }

    function areaOf(table) {
        for (var i = 0; i < plan.areas.length; i++) {
            if (plan.areas[i].tables.indexOf(table) !== -1) { return plan.areas[i]; }
        }
        return null;
    }

    function currentArea() {
        var found = null;
        plan.areas.forEach(function (a) { if (a.id === areaId) { found = a; } });
        return found;
    }

    function describe(table) {
        var area = areaOf(table);
        var parts = ['Table ' + table.number, seatsText(table.seats)];
        if (area) { parts.push(area.name); }
        if (PLACEMENT_TEXT[table.placement]) { parts.push(PLACEMENT_TEXT[table.placement]); }
        return parts.join(' \u00b7 ');
    }

    function defaultArea() {
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        var area = best ? areaOf(best) : null;
        return (area || plan.areas[0] || {}).id;
    }

    // ---- the line in the booking summary ----

    function pick(text, canOpen) {
        ui.pickBox.hidden = false;
        ui.pickText.textContent = text;
        ui.openButton.hidden = !canOpen;
    }

    function updatePick() {
        if (!plan) { return; }
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        if (!plan.areas.length) { pick('Assigned automatically.', false); return; }
        pick(best ? 'Assigned automatically: ' + describe(best) : 'No table is free for your party at this time.', true);
    }

    // ---- drawing ----

    function renderTabs() {
        ui.tabs.textContent = '';
        plan.areas.forEach(function (area) {
            var tab = el('button', 'floor-tab');
            tab.type = 'button';
            tab.setAttribute('role', 'tab');
            tab.setAttribute('aria-selected', String(area.id === areaId));
            tab.appendChild(el('span', null, area.name));
            var count = el('span', 'floor-count' + (area.open === 0 ? ' is-none' : ''), area.open + '/' + area.total);
            count.title = area.open + ' of ' + area.total + ' tables free for your party';
            tab.appendChild(count);
            tab.addEventListener('click', function () {
                areaId = area.id;
                renderTabs();
                renderCanvas();
            });
            ui.tabs.appendChild(tab);
        });
    }

    // One small chair per seat, half along the top edge and half along the bottom.
    function addChairs(button, table) {
        var top = Math.ceil(table.seats / 2);
        [[top, 'top'], [table.seats - top, 'bottom']].forEach(function (row) {
            for (var i = 0; i < row[0]; i++) {
                var chair = el('span', 'ft-chair ft-chair-' + row[1]);
                chair.style.left = ((i + 0.5) / row[0] * 100) + '%';
                chair.setAttribute('aria-hidden', 'true');
                button.appendChild(chair);
            }
        });
    }

    function tableButton(table) {
        var button = el('button', 'floor-table ' + (STATE_CLASS[table.state] || '') + ' ft-' + table.shape.toLowerCase());
        button.type = 'button';
        button.style.setProperty('--c', table.col);
        button.style.setProperty('--r', table.row);
        button.style.setProperty('--w', table.width);
        button.style.setProperty('--h', table.height);
        button.appendChild(el('span', 'ft-num', 'T' + table.number));
        button.appendChild(el('span', 'ft-seats', seatsText(table.seats)));
        addChairs(button, table);
        var label = describe(table) + ', ' + (STATE_TEXT[table.state] || table.state);
        button.setAttribute('aria-label', label);
        button.title = label;
        var pickable = table.state === 'FREE' || table.state === 'YOURS';
        if (!pickable) { button.setAttribute('aria-disabled', 'true'); }
        if (table.id === chosen) { button.classList.add('is-chosen'); }
        button.setAttribute('aria-pressed', String(table.id === chosen));
        button.addEventListener('click', function () {
            if (!pickable) { return; }
            chosen = chosen === table.id ? null : table.id;
            renderCanvas();
        });
        return button;
    }

    function renderCanvas() {
        var area = currentArea();
        ui.canvas.textContent = '';
        var cols = 0;
        var rows = 0;
        if (area) {
            area.tables.forEach(function (t) {
                cols = Math.max(cols, t.col + t.width);
                rows = Math.max(rows, t.row + t.height);
                ui.canvas.appendChild(tableButton(t));
            });
        }
        ui.canvas.style.setProperty('--cols', Math.max(cols, 1));
        ui.canvas.style.setProperty('--rows', Math.max(rows, 1));
        ui.canvas.dataset.cols = String(Math.max(cols, 1));
        if (!area || area.tables.length === 0) { ui.canvas.appendChild(el('p', 'muted', 'No tables in this area.')); }
        fit();
        renderDetail();
    }

    // Make the cells as big as the dialog allows, so the room fills the space.
    function fit() {
        if (!ui || !plan || !ui.dialog.open) { return; }
        var cols = parseInt(ui.canvas.dataset.cols || '1', 10);
        var style = window.getComputedStyle(ui.scroll);
        var room = ui.scroll.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
        var cell = Math.max(MIN_CELL, Math.min(MAX_CELL, Math.floor(room / cols)));
        ui.canvas.style.setProperty('--cell', cell + 'px');
        ui.hint.hidden = cell * cols <= room;     // the plan is wider than the screen: tell people to swipe
    }

    function renderDetail() {
        var table = chosen === null ? null : find(chosen);
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        ui.detail.textContent = '';
        if (table) {
            ui.detail.appendChild(el('h3', null, 'Selected'));
            ui.detail.appendChild(el('p', 'fd-strong', describe(table)));
            ui.detail.appendChild(el('p', 'muted',
                'For now the table is assigned automatically, so this one is not held for you.'));
        } else {
            ui.detail.appendChild(el('h3', null, 'Best available'));
            ui.detail.appendChild(el('p', 'fd-strong', best ? describe(best) : 'No table is free for your party.'));
            ui.detail.appendChild(el('p', 'muted',
                'For ' + plan.guests + (plan.guests === 1 ? ' guest' : ' guests')
                + '. Booking assigns this table automatically for now. Tap a free table to look at it.'));
        }
    }

    function render() {
        if (!plan.areas.length) {
            ui.tabs.textContent = '';
            ui.canvas.textContent = '';
            message('No table map for this restaurant yet.');
            return;
        }
        message('');
        renderTabs();
        renderCanvas();
    }

    function message(text) {
        ui.message.textContent = text || '';
        ui.message.hidden = !text;
    }

    // ---- loading ----

    function load(quiet) {
        var mine = ++request;
        var url = '/api/floor?restaurantId=' + encodeURIComponent(ctx.restaurantId)
            + '&slotId=' + encodeURIComponent(ctx.slotId) + '&guests=' + encodeURIComponent(ctx.guests);
        return window.GS.api(url).then(function (body) {
            if (mine !== request) { return; }
            var keepArea = areaId;
            var keepChosen = chosen;
            plan = body.data;
            areaId = defaultArea();
            plan.areas.forEach(function (a) { if (a.id === keepArea) { areaId = keepArea; } });
            var again = keepChosen === null ? null : find(keepChosen);
            chosen = again && again.state === 'FREE' ? keepChosen : null;
            updatePick();
            if (ui.dialog.open) { render(); }
        }).catch(function () {
            if (mine !== request) { return; }
            if (!quiet || !plan) {
                plan = null;
                pick('The table map could not be loaded. You can still book.', false);
                if (ui.dialog.open) { message('The table map could not be loaded.'); }
            }
        });
    }

    // ---- public ----

    /** Starts watching one slot: fetches its floor plan and shows the summary line. */
    function track(restaurantId, slotId, guests, label) {
        if (!ready()) { return; }
        var sameSlot = ctx && ctx.restaurantId === restaurantId && ctx.slotId === slotId;
        ctx = { restaurantId: restaurantId, slotId: slotId, guests: guests, label: label };
        if (!sameSlot) { plan = null; areaId = null; chosen = null; }
        pick('Looking at the tables\u2026', false);
        load(false);
    }

    function open() {
        if (!ready() || !ctx || !plan) { return; }
        ui.sub.textContent = ctx.label + ' \u00b7 ' + ctx.guests + (ctx.guests === 1 ? ' guest' : ' guests');
        message('');
        if (!ui.dialog.open) { ui.dialog.showModal(); }
        render();
        load(true);                       // refresh quietly: somebody may have taken a table meanwhile
    }

    function close() {
        if (ui && ui.dialog.open) { ui.dialog.close(); }
    }

    function isOpen() {
        return !!(ui && ui.dialog.open);
    }

    function clear() {
        request += 1;
        ctx = null;
        plan = null;
        areaId = null;
        chosen = null;
        if (ready()) {
            close();
            ui.pickBox.hidden = true;
        }
    }

    return { track: track, open: open, close: close, clear: clear, isOpen: isOpen };
})();
