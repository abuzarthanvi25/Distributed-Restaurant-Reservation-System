/* =========================================
   GatherSeat UI helpers: toasts, confirm dialog, menus, mobile nav, theme, notifications bell
========================================= */

(function () {
    'use strict';

    var ctx = document.body ? document.body.getAttribute('data-ctx') || '' : '';

    function svg(name) {
        var ns = 'http://www.w3.org/2000/svg';
        var icon = document.createElementNS(ns, 'svg');
        icon.setAttribute('class', 'icon');
        icon.setAttribute('aria-hidden', 'true');
        var use = document.createElementNS(ns, 'use');
        use.setAttribute('href', '#i-' + name);
        icon.appendChild(use);
        return icon;
    }

    // ---- toasts ----

    /** kind: success | warning | error | info. An optional link can follow the text. */
    function toast(text, kind, link) {
        var host = document.getElementById('toasts');
        if (!host) { return; }
        var type = kind || 'info';
        var item = document.createElement('div');
        item.className = 'toast toast-' + type;
        item.setAttribute('role', type === 'error' ? 'alert' : 'status');
        item.appendChild(svg(type === 'success' ? 'check-circle' : type === 'info' ? 'info' : 'alert'));
        var body = document.createElement('div');
        body.className = 'toast-body';
        body.appendChild(document.createTextNode(text));
        if (link) {
            body.appendChild(document.createTextNode(' '));
            var a = document.createElement('a');
            a.href = ctx + link.href;
            a.textContent = link.text;
            body.appendChild(a);
        }
        item.appendChild(body);
        var close = document.createElement('button');
        close.type = 'button';
        close.className = 'icon-btn';
        close.setAttribute('aria-label', 'Dismiss');
        close.appendChild(svg('x'));
        close.addEventListener('click', function () { item.remove(); });
        item.appendChild(close);
        host.appendChild(item);
        // Errors and warnings stay longer; nothing stays forever.
        setTimeout(function () { item.remove(); }, type === 'success' || type === 'info' ? 6000 : 12000);
    }

    // ---- confirm dialog (native <dialog>) ----

    /**
     * Resolves true when the user confirms, false otherwise.
     * options: {title, message, confirmText, cancelText, danger}
     */
    function confirmDialog(options) {
        return new Promise(function (resolve) {
            var dialog = document.createElement('dialog');
            dialog.className = 'dialog';
            dialog.setAttribute('aria-labelledby', 'dlg-title');
            dialog.innerHTML =
                '<div class="dialog-body"><h2 id="dlg-title"></h2><p class="muted" id="dlg-msg"></p>' +
                '<div class="dialog-actions"><button type="button" class="btn btn-secondary" data-act="cancel"></button>' +
                '<button type="button" class="btn" data-act="ok"></button></div></div>';
            dialog.querySelector('#dlg-title').textContent = options.title || 'Are you sure?';
            dialog.querySelector('#dlg-msg').textContent = options.message || '';
            var cancelBtn = dialog.querySelector('[data-act=cancel]');
            var okBtn = dialog.querySelector('[data-act=ok]');
            cancelBtn.textContent = options.cancelText || 'Keep it';
            okBtn.textContent = options.confirmText || 'Confirm';
            if (options.danger) { okBtn.classList.add('btn-danger-solid'); }

            var result = false;
            cancelBtn.addEventListener('click', function () { dialog.close(); });
            okBtn.addEventListener('click', function () { result = true; dialog.close(); });
            dialog.addEventListener('close', function () { dialog.remove(); resolve(result); });
            // Click on the backdrop closes the dialog.
            dialog.addEventListener('click', function (e) { if (e.target === dialog) { dialog.close(); } });
            document.body.appendChild(dialog);
            dialog.showModal();
            cancelBtn.focus();
        });
    }

    // ---- popovers (user menu, notifications) ----

    function popover(buttonId, panelId, onOpen) {
        var button = document.getElementById(buttonId);
        var panel = document.getElementById(panelId);
        if (!button || !panel) { return null; }

        function close() {
            panel.hidden = true;
            button.setAttribute('aria-expanded', 'false');
        }
        function open() {
            closeAll();
            panel.hidden = false;
            button.setAttribute('aria-expanded', 'true');
            if (onOpen) { onOpen(); }
        }
        button.addEventListener('click', function (e) {
            e.stopPropagation();
            if (panel.hidden) { open(); } else { close(); }
        });
        panel.addEventListener('click', function (e) { e.stopPropagation(); });
        popover.all.push({ close: close, button: button, panel: panel });
        return { open: open, close: close };
    }
    popover.all = [];

    function closeAll() { popover.all.forEach(function (p) { p.close(); }); }

    // ---- theme ----

    function currentTheme() {
        var attr = document.documentElement.getAttribute('data-theme');
        if (attr) { return attr; }
        return window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
    }

    function applyThemeLabel() {
        var label = document.getElementById('theme-label');
        var toggle = document.getElementById('theme-toggle');
        if (!label || !toggle) { return; }
        var dark = currentTheme() === 'dark';
        label.textContent = dark ? 'Light mode' : 'Dark mode';
        var use = toggle.querySelector('use');
        if (use) { use.setAttribute('href', dark ? '#i-sun' : '#i-moon'); }
    }

    function toggleTheme() {
        var next = currentTheme() === 'dark' ? 'light' : 'dark';
        document.documentElement.setAttribute('data-theme', next);
        try { localStorage.setItem('gs-theme', next); } catch (e) { /* storage blocked: applies for this page only */ }
        applyThemeLabel();
    }

    // ---- notifications bell ----

    // The server keeps the notifications (the booking and group procedures write them). The page polls the list
    // while it is visible, shows the unread count on the bell, and marks the list read when the bell is opened.

    var NOTIF_POLL_MS = 15000;
    var NOTIF_TOASTS = { GROUP_INVITE: 1, GROUP_RESPONSE: 1, GROUP_CONFIRMED: 1, GROUP_CANCELLED: 1, GROUP_EXPIRED: 1 };
    var notifTime = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' });
    var notifItems = [];
    var notifSeenId = null;      // newest id already shown; null until the first load (no toasts for old ones)
    var notifTimer = null;

    function renderNotifications(unread) {
        var list = document.getElementById('notif-list');
        var empty = document.getElementById('notif-empty');
        var count = document.getElementById('bell-count');
        var bell = document.getElementById('bell');
        if (!list) { return; }
        list.textContent = '';
        notifItems.forEach(function (n) {
            var li = document.createElement('li');
            li.className = 'notif-item' + (n.read ? '' : ' is-unread');
            var body = document.createElement(n.link ? 'a' : 'div');
            if (n.link) { body.href = ctx + n.link; }
            var text = document.createElement('span');
            text.textContent = n.message;
            var time = document.createElement('time');
            time.className = 'muted';
            time.dateTime = n.createdAt;
            time.textContent = notifTime.format(new Date(n.createdAt));
            body.appendChild(text);
            body.appendChild(time);
            if (!n.read) {
                var flag = document.createElement('span');
                flag.className = 'visually-hidden';
                flag.textContent = 'Unread. ';
                li.appendChild(flag);
            }
            li.appendChild(body);
            list.appendChild(li);
        });
        if (empty) { empty.hidden = notifItems.length > 0; }
        if (count) {
            count.textContent = unread > 9 ? '9+' : String(unread);
            count.hidden = unread === 0;
        }
        if (bell) {
            bell.setAttribute('aria-label', unread > 0 ? 'Notifications, ' + unread + ' unread' : 'Notifications');
        }
    }

    function refreshNotifications() {
        if (!window.GS) { return Promise.resolve(); }
        return GS.api('/api/notifications').then(function (body) {
            var items = body.data.items || [];
            var newest = items.length ? items[0].id : 0;
            // Tell about what arrived since the last look (not on the first load, and not about our own actions).
            if (notifSeenId !== null) {
                items.filter(function (n) { return !n.read && n.id > notifSeenId && NOTIF_TOASTS[n.type]; })
                    .reverse().slice(-3)
                    .forEach(function (n) { toast(n.message, 'info', n.link ? { href: n.link, text: 'Open' } : null); });
            }
            notifSeenId = Math.max(notifSeenId || 0, newest);
            notifItems = items;
            renderNotifications(body.data.unread);
        }).catch(function () { /* the bell keeps what it had; the next poll tries again */ });
    }

    function markNotificationsRead() {
        if (!window.GS || notifItems.length === 0 || notifItems[0].read) { return; }
        var upTo = notifItems[0].id;
        // The list on screen keeps its unread markers until the next refresh; the count clears at once.
        renderNotifications(0);
        GS.api('/api/notifications', { method: 'POST', body: { upTo: upTo } })
            .catch(refreshNotifications);      // if it failed, show the true count again
    }

    function onBellOpen() {
        refreshNotifications().then(markNotificationsRead);
    }

    function startNotificationPolling() {
        if (!document.getElementById('bell')) { return; }
        function schedule() {
            clearTimeout(notifTimer);
            if (!document.hidden) { notifTimer = setTimeout(function () { refreshNotifications().then(schedule); }, NOTIF_POLL_MS); }
        }
        document.addEventListener('visibilitychange', function () {
            if (!document.hidden) { refreshNotifications().then(schedule); } else { clearTimeout(notifTimer); }
        });
        refreshNotifications().then(schedule);
    }

    // ---- start ----

    document.addEventListener('DOMContentLoaded', function () {
        popover('user-btn', 'user-menu');
        popover('bell', 'notif-panel', onBellOpen);
        document.addEventListener('click', closeAll);
        document.addEventListener('keydown', function (e) {
            if (e.key === 'Escape') {
                popover.all.forEach(function (p) {
                    if (!p.panel.hidden) { p.close(); p.button.focus(); }
                });
                var nav = document.getElementById('main-nav');
                if (nav && nav.classList.contains('is-open')) { nav.classList.remove('is-open'); }
            }
        });

        var toggle = document.getElementById('theme-toggle');
        if (toggle) { toggle.addEventListener('click', toggleTheme); applyThemeLabel(); }

        var navToggle = document.getElementById('nav-toggle');
        var nav = document.getElementById('main-nav');
        if (navToggle && nav) {
            navToggle.addEventListener('click', function (e) {
                e.stopPropagation();
                var open = nav.classList.toggle('is-open');
                navToggle.setAttribute('aria-expanded', String(open));
            });
        }

        startNotificationPolling();

        // A live "notification" event (once the event bridge exists) just makes the bell look sooner.
        if (typeof GSEvents !== 'undefined') {
            GSEvents.on('notification', function () { refreshNotifications(); });
        }
    });

    window.GSUI = { toast: toast, confirm: confirmDialog, icon: svg };
})();
