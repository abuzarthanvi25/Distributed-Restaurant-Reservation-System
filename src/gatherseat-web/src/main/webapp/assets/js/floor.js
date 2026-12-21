/* =========================================
   GatherSeat - floor plan of a restaurant for one time slot
   The booking summary shows one line ("Assigned automatically: Table 2 ...") and a "Choose a table" button.
   The button opens a large dialog that draws the areas (main hall, terrace, ...) and tables from
   GET /api/floor, scaled to fit the screen. Tapping a free table chooses it: the booking (or group hold) then
   asks for that table (chosenTable). Without a choice the server gives the smallest free table that fits.
   The group page uses the same dialog read-only (showTable) to point out the table held for the group.
========================================= */

var GSFloor = (function () {
    'use strict';

    var MIN_CELL = 32;                   // px per grid cell: never smaller than this (the plan scrolls instead)
    var MAX_CELL = 60;                   // ... and never bigger than this
    var HEIGHT_FLOOR = 42;               // fitting the height never shrinks cells below this
    var STATE_TEXT = { FREE: 'available', TOO_SMALL: 'too small for your party', TAKEN: 'taken', YOURS: 'yours' };
    var STATE_CLASS = { FREE: 'ft-free', TOO_SMALL: 'ft-small', TAKEN: 'ft-taken', YOURS: 'ft-yours' };
    var STATE_WORD = { FREE: 'Available', TOO_SMALL: 'Too small', TAKEN: 'Taken', YOURS: 'Your table' };
    var PLACEMENT_SHORT = { WINDOW: 'Window', BOOTH: 'Booth', BAR: 'Bar', OUTDOOR: 'Outdoor', PRIVATE: 'Private' };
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
    var mode = 'choose';                 // 'choose' on the booking page, 'view' when showing a group's table
    var target = null;                   // in 'view' mode: id of the table to point out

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
            stat: document.getElementById('floor-stat'),
            title: document.getElementById('floor-dialog-title'),
            pickBox: document.getElementById('table-pick'),          // booking page only
            pickText: document.getElementById('table-pick-text'),
            openButton: document.getElementById('floor-open'),
            autoButton: document.getElementById('floor-auto'),
            note: document.getElementById('table-pick-note'),
            done: document.getElementById('floor-done')
        };
        if (ui.openButton) { ui.openButton.addEventListener('click', open); }
        if (ui.autoButton) {
            ui.autoButton.addEventListener('click', function () { choose(null); });
        }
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
        var aimed = mode === 'view' && target !== null ? find(target) : null;
        if (aimed) { return areaOf(aimed).id; }
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        var area = best ? areaOf(best) : null;
        return (area || plan.areas[0] || {}).id;
    }

    // ---- the line in the booking summary ----

    function pick(text, canOpen) {
        if (!ui.pickBox) { return; }
        ui.pickBox.hidden = false;
        ui.pickText.textContent = text;
        ui.openButton.hidden = !canOpen;
        ui.openButton.textContent = chosen === null ? 'Choose a table' : 'Change table';
        ui.autoButton.hidden = !canOpen || chosen === null;
    }

    function updatePick() {
        if (!plan) { return; }
        if (!plan.areas.length) { pick('The best free table that fits.', false); return; }
        var table = chosen === null ? null : find(chosen);
        if (table) { pick('Your choice: ' + describe(table), true); return; }
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        pick(best ? 'Best free table: ' + describe(best) : 'No table is free for your party at this time.', true);
    }

    /** A short message under the table line, for example when the chosen table was just taken. */
    function note(text) {
        if (!ui || !ui.note) { return; }
        ui.note.textContent = text || '';
        ui.note.hidden = !text;
    }

    function choose(id) {
        chosen = id;
        note('');
        updatePick();
        if (ui.dialog.open) { renderCanvas(); }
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

    // One chair per seat along the two long sides of the table, like a real floor plan.
    function addChairs(button, table) {
        var upright = table.height > table.width;
        var first = Math.ceil(table.seats / 2);
        var sides = upright ? [[first, 'left'], [table.seats - first, 'right']]
                            : [[first, 'top'], [table.seats - first, 'bottom']];
        sides.forEach(function (side) {
            for (var i = 0; i < side[0]; i++) {
                var chair = el('span', 'ft-chair ft-chair-' + side[1]);
                var at = ((i + 0.5) / side[0] * 100) + '%';
                if (upright) { chair.style.top = at; } else { chair.style.left = at; }
                chair.setAttribute('aria-hidden', 'true');
                button.appendChild(chair);
            }
        });
    }

    function tableButton(table) {
        // Read-only map (group page): tables are plain labelled shapes, not buttons, so nothing can be chosen.
        var readOnly = mode === 'view';
        var button = el(readOnly ? 'div' : 'button',
            'floor-table ' + (STATE_CLASS[table.state] || '') + ' ft-' + table.shape.toLowerCase()
            + (readOnly ? ' is-static' : ''));
        if (readOnly) { button.setAttribute('role', 'img'); } else { button.type = 'button'; }
        button.style.setProperty('--c', table.col);
        button.style.setProperty('--r', table.row);
        button.style.setProperty('--w', table.width);
        button.style.setProperty('--h', table.height);
        if (table.height > table.width) { button.classList.add('is-upright'); }

        // Like the reference: number at the top, seats and the status in words at the bottom, status bar on the edge (drawn in CSS).
        button.appendChild(el('span', 'ft-num', 'T' + table.number));
        var info = el('span', 'ft-info');
        var facts = seatsText(table.seats) + (PLACEMENT_SHORT[table.placement] ? ' \u00b7 ' + PLACEMENT_SHORT[table.placement] : '');
        info.appendChild(el('span', 'ft-seats', facts));
        var word = mode === 'choose' && table.id === chosen ? 'Your pick' : (STATE_WORD[table.state] || table.state);
        info.appendChild(el('span', 'ft-state', word));
        button.appendChild(info);
        addChairs(button, table);

        var label = describe(table) + ', ' + (STATE_TEXT[table.state] || table.state);
        button.setAttribute('aria-label', label);
        button.title = label;
        if (table.id === target) { button.classList.add('is-target'); }
        if (readOnly) { return button; }

        var pickable = table.state === 'FREE';
        if (!pickable) { button.setAttribute('aria-disabled', 'true'); }
        if (table.id === chosen) { button.classList.add('is-chosen'); }
        button.setAttribute('aria-pressed', String(table.id === chosen));
        button.addEventListener('click', function () {
            if (!pickable) { return; }
            choose(chosen === table.id ? null : table.id);   // tapping the chosen table again lets us choose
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
        ui.canvas.dataset.rows = String(Math.max(rows, 1));
        if (!area || area.tables.length === 0) { ui.canvas.appendChild(el('p', 'muted', 'No tables in this area.')); }
        fit();
        renderDetail();
    }

    // Make the cells as big as the dialog allows, so the room fills the space.
    function fit() {
        if (!ui || !plan || !ui.dialog.open) { return; }
        var cols = parseInt(ui.canvas.dataset.cols || '1', 10);
        var rows = parseInt(ui.canvas.dataset.rows || '1', 10);
        var style = window.getComputedStyle(ui.scroll);
        var room = ui.scroll.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
        var cell = Math.floor(room / cols);
        // On wide screens also fit the height, so the whole room shows without scrolling.
        if (window.innerWidth >= 900) {
            var others = ui.dialog.offsetHeight - ui.scroll.offsetHeight;
            var free = window.innerHeight - 32 - others - parseFloat(style.paddingTop) - parseFloat(style.paddingBottom);
            var byHeight = Math.floor(free / rows);
            if (byHeight < cell) { cell = Math.max(byHeight, HEIGHT_FLOOR); }   // below that, scroll instead
        }
        cell = Math.max(MIN_CELL, Math.min(MAX_CELL, cell));
        ui.canvas.style.setProperty('--cell', cell + 'px');
        ui.hint.hidden = cell * cols <= room;     // the plan is wider than the screen: tell people to swipe
    }

    function renderDetail() {
        var table = chosen === null ? null : find(chosen);
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        var free = 0;
        var total = 0;
        plan.areas.forEach(function (a) { free += a.open; total += a.total; });
        ui.stat.textContent = '';
        ui.stat.appendChild(el('span', 'fd-stat-value', free + '/' + total));
        ui.stat.appendChild(el('span', 'fd-stat-label', 'tables free for ' + plan.guests + (plan.guests === 1 ? ' guest' : ' guests')));

        ui.detail.textContent = '';
        ui.stat.hidden = mode === 'view';
        ui.done.textContent = mode === 'choose' && table ? 'Use this table' : 'Done';
        if (mode === 'view') {
            var mineTable = find(target);
            if (!mineTable) {
                ui.detail.appendChild(el('span', null, 'The group\u2019s table is no longer on the map.'));
                return;
            }
            ui.detail.appendChild(el('span', null, 'Your group\u2019s table: '));
            ui.detail.appendChild(el('strong', null, describe(mineTable)));
            ui.detail.appendChild(el('span', 'muted', '. The organizer\u2019s booking decides the table.'));
            return;
        }
        if (table) {
            ui.detail.appendChild(el('span', null, 'Selected: '));
            ui.detail.appendChild(el('strong', null, describe(table)));
            ui.detail.appendChild(el('span', 'muted', '. Tap it again to let us choose.'));
        } else if (best) {
            ui.detail.appendChild(el('span', null, 'Best free table: '));
            ui.detail.appendChild(el('strong', null, describe(best)));
            ui.detail.appendChild(el('span', 'muted', '. Tap any available table to choose it instead.'));
        } else {
            ui.detail.appendChild(el('span', null, 'No table is free for your party at this time.'));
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
            if (keepChosen !== null && chosen === null) {
                note(again && again.state === 'TOO_SMALL'
                    ? 'Table ' + again.number + ' is too small for your party now, so we will choose one.'
                    : 'The table you chose was just taken, so we will choose one.');
            }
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
        mode = 'choose';
        target = null;
        var sameSlot = ctx && ctx.restaurantId === restaurantId && ctx.slotId === slotId;
        ctx = { restaurantId: restaurantId, slotId: slotId, guests: guests, label: label };
        if (!sameSlot) { plan = null; areaId = null; chosen = null; note(''); }
        pick('Looking at the tables\u2026', false);
        load(false);
    }

    function open() {
        if (!ready() || !ctx || !plan) { return; }
        ui.title.textContent = 'Choose your table';
        ui.sub.textContent = ctx.label + ' \u00b7 ' + ctx.guests + (ctx.guests === 1 ? ' guest' : ' guests');
        message('');
        if (!ui.dialog.open) { ui.dialog.showModal(); }
        render();
        load(true);                       // refresh quietly: somebody may have taken a table meanwhile
    }

    /**
     * Read-only: opens the map of one slot with a given table pointed out (the group page uses it for the
     * group's table). Nothing on it can be tapped or chosen.
     */
    function showTable(options) {
        if (!ready()) { return; }
        mode = 'view';
        target = options.tableId;
        ctx = { restaurantId: options.restaurantId, slotId: options.slotId, guests: options.guests, label: options.label };
        plan = null;
        areaId = null;
        chosen = null;
        ui.title.textContent = options.title || 'Your table';
        ui.sub.textContent = options.label;
        ui.tabs.textContent = '';
        ui.canvas.textContent = '';
        ui.detail.textContent = '';
        ui.stat.hidden = true;
        message('Loading the table map\u2026');
        if (!ui.dialog.open) { ui.dialog.showModal(); }
        var mine = ++request;
        var url = '/api/floor?restaurantId=' + encodeURIComponent(ctx.restaurantId)
            + '&slotId=' + encodeURIComponent(ctx.slotId) + '&guests=' + encodeURIComponent(ctx.guests);
        window.GS.api(url).then(function (body) {
            if (mine !== request) { return; }
            plan = body.data;
            areaId = defaultArea();
            render();
        }).catch(function (error) {
            if (mine !== request) { return; }
            message(error && error.status === 404
                ? 'This time has passed, so the table map is no longer shown.'
                : 'The table map could not be loaded. Please try again.');
        });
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
            note('');
            ui.pickBox.hidden = true;
        }
    }

    /** One line for a table as the API gives it ({number, seats, area, placement}): "Table 2 · 4 seats · Main Hall". */
    function tableText(table) {
        var parts = ['Table ' + table.number, seatsText(table.seats)];
        if (table.area) { parts.push(table.area); }
        if (PLACEMENT_TEXT[table.placement]) { parts.push(PLACEMENT_TEXT[table.placement]); }
        return parts.join(' \u00b7 ');
    }

    /** "Table 2 · 4 seats · Main Hall" for a table of the current map, or null when it is not on it. */
    function describeTable(id) {
        var table = plan && id !== null && id !== undefined ? find(id) : null;
        return table ? describe(table) : null;
    }

    /** The id of the table the customer chose, or null to let the server choose. */
    function chosenTable() {
        return mode === 'choose' ? chosen : null;
    }

    /** After the server said the chosen table is gone: forget it, say so and reload the map. */
    function tableRefused(text) {
        if (!ready() || !ctx) { return; }
        chosen = null;
        note(text);
        updatePick();
        load(true);
    }

    return {
        track: track, open: open, showTable: showTable, close: close, clear: clear, isOpen: isOpen,
        chosenTable: chosenTable, tableRefused: tableRefused, tableText: tableText,
        describeTable: describeTable
    };
})();
