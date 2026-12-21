/* =========================================
   GatherSeat - floor plan of a restaurant for one time slot
   Draws the areas (main hall, terrace, ...) and tables from GET /api/floor into the booking summary.
   Display only for now: the table a booking gets is still assigned by the server.
========================================= */

var GSFloor = (function () {
    'use strict';

    var CELL = 22;                       // px per grid cell, matches --floor-cell in gs.css
    var STATE_TEXT = { FREE: 'available', TOO_SMALL: 'too small for your party', TAKEN: 'taken', YOURS: 'yours' };
    var STATE_CLASS = { FREE: 'ft-free', TOO_SMALL: 'ft-small', TAKEN: 'ft-taken', YOURS: 'ft-yours' };
    var PLACEMENT_TEXT = {
        STANDARD: '', WINDOW: 'by the window', BOOTH: 'booth', BAR: 'at the bar', OUTDOOR: 'outdoors', PRIVATE: 'private'
    };

    var section, tabsEl, scrollEl, canvasEl, detailEl, messageEl;
    var plan = null;                     // last floor plan from the server
    var areaId = null;                   // area tab on show
    var chosen = null;                   // id of the table the customer tapped
    var request = 0;                     // lets a late reply for an older slot be ignored

    function el(tag, className, text) {
        var node = document.createElement(tag);
        if (className) { node.className = className; }
        if (text !== undefined) { node.textContent = text; }
        return node;
    }

    function ready() {
        if (section) { return true; }
        section = document.getElementById('floor');
        if (!section) { return false; }
        tabsEl = document.getElementById('floor-tabs');
        scrollEl = document.getElementById('floor-scroll');
        canvasEl = document.getElementById('floor-canvas');
        detailEl = document.getElementById('floor-detail');
        messageEl = document.getElementById('floor-message');
        return true;
    }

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

    function describe(table) {
        var area = areaOf(table);
        var parts = ['Table ' + table.number, seatsText(table.seats)];
        if (area) { parts.push(area.name); }
        if (PLACEMENT_TEXT[table.placement]) { parts.push(PLACEMENT_TEXT[table.placement]); }
        return parts.join(' \u00b7 ');
    }

    function message(text) {
        messageEl.textContent = text || '';
        messageEl.hidden = !text;
    }

    function showWhole(visible) {
        tabsEl.hidden = !visible;
        scrollEl.hidden = !visible;
        detailEl.hidden = !visible;
        var legend = document.getElementById('floor-legend');
        if (legend) { legend.hidden = !visible; }
    }

    // ---- drawing ----

    function renderTabs() {
        tabsEl.textContent = '';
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
            tabsEl.appendChild(tab);
        });
    }

    // One small chair per seat, half along the top edge and half along the bottom.
    function addChairs(button, table) {
        var top = Math.ceil(table.seats / 2);
        var rows = [[top, 'top'], [table.seats - top, 'bottom']];
        rows.forEach(function (row) {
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
        button.style.left = table.col * CELL + 'px';
        button.style.top = table.row * CELL + 'px';
        button.style.width = table.width * CELL + 'px';
        button.style.height = table.height * CELL + 'px';
        button.appendChild(el('span', 'ft-num', 'T' + table.number));
        button.appendChild(el('span', 'ft-seats', String(table.seats)));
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
        var area = null;
        plan.areas.forEach(function (a) { if (a.id === areaId) { area = a; } });
        canvasEl.textContent = '';
        if (!area || area.tables.length === 0) {
            canvasEl.style.width = '';
            canvasEl.style.height = '';
            canvasEl.appendChild(el('p', 'muted', 'No tables in this area.'));
            renderDetail();
            return;
        }
        var cols = 0;
        var rows = 0;
        area.tables.forEach(function (t) {
            cols = Math.max(cols, t.col + t.width);
            rows = Math.max(rows, t.row + t.height);
            canvasEl.appendChild(tableButton(t));
        });
        canvasEl.style.width = cols * CELL + 'px';
        canvasEl.style.height = rows * CELL + 'px';
        renderDetail();
    }

    function renderDetail() {
        var table = chosen === null ? null : find(chosen);
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        detailEl.textContent = '';
        if (table) {
            detailEl.appendChild(el('strong', null, describe(table)));
            detailEl.appendChild(el('span', 'muted',
                '. For now the table is assigned automatically, so this one is not held for you.'));
        } else if (best) {
            detailEl.appendChild(el('span', null, 'Best available for ' + plan.guests + (plan.guests === 1 ? ' guest' : ' guests') + ': '));
            detailEl.appendChild(el('strong', null, describe(best)));
            detailEl.appendChild(el('span', 'muted', '. Booking assigns it automatically for now.'));
        } else {
            detailEl.appendChild(el('span', null, 'No table is free for your party at this time.'));
        }
    }

    function render() {
        if (!plan.areas.length) { showWhole(false); message('No table map for this restaurant yet.'); return; }
        message('');
        showWhole(true);
        renderTabs();
        renderCanvas();
    }

    // The first area that holds the best-fit table, otherwise the first area.
    function defaultArea() {
        var best = plan.suggestedTableId === null ? null : find(plan.suggestedTableId);
        var area = best ? areaOf(best) : null;
        return (area || plan.areas[0] || {}).id;
    }

    // ---- public ----

    function show(restaurantId, slotId, guests) {
        if (!ready()) { return; }
        var mine = ++request;
        section.hidden = false;
        showWhole(false);
        message('Loading tables\u2026');
        var url = '/api/floor?restaurantId=' + encodeURIComponent(restaurantId)
            + '&slotId=' + encodeURIComponent(slotId) + '&guests=' + encodeURIComponent(guests);
        window.GS.api(url).then(function (body) {
            if (mine !== request) { return; }
            var keepArea = areaId;
            var keepChosen = chosen;
            plan = body.data;
            areaId = defaultArea();
            plan.areas.forEach(function (a) { if (a.id === keepArea) { areaId = keepArea; } });
            var again = keepChosen === null ? null : find(keepChosen);
            chosen = again && again.state === 'FREE' ? keepChosen : null;
            render();
        }).catch(function () {
            if (mine !== request) { return; }
            plan = null;
            message('The table map could not be loaded. You can still book.');
        });
    }

    function clear() {
        request += 1;
        plan = null;
        areaId = null;
        chosen = null;
        if (ready()) { section.hidden = true; }
    }

    return { show: show, clear: clear };
})();
