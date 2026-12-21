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

    var unread = 0;

    function addNotification(text) {
        var list = document.getElementById('notif-list');
        var empty = document.getElementById('notif-empty');
        var count = document.getElementById('bell-count');
        var panel = document.getElementById('notif-panel');
        if (!list) { return; }
        var item = document.createElement('li');
        item.textContent = text;
        list.insertBefore(item, list.firstChild);
        if (empty) { empty.hidden = true; }
        if (count && panel && panel.hidden) {
            unread += 1;
            count.textContent = unread > 9 ? '9+' : String(unread);
            count.hidden = false;
        }
    }

    function clearUnread() {
        unread = 0;
        var count = document.getElementById('bell-count');
        if (count) { count.hidden = true; }
        markServerRead();
    }

    // ---- notifications stored on the server (group invitations and answers) ----

    var newestId = 0;       // highest notification id shown
    var markedUpTo = 0;     // highest id already marked read on the server
    var NOTIF_POLL_MS = 15000;

    // "5 min ago" style label; the full date goes in the tooltip.
    function timeAgo(iso) {
        var then = new Date(iso);
        if (isNaN(then.getTime())) { return ''; }
        var sec = Math.max(0, Math.round((Date.now() - then.getTime()) / 1000));
        if (sec < 60) { return 'just now'; }
        var min = Math.floor(sec / 60);
        if (min < 60) { return min + ' min ago'; }
        var hr = Math.floor(min / 60);
        if (hr < 24) { return hr + ' h ago'; }
        var days = Math.floor(hr / 24);
        if (days === 1) { return 'yesterday'; }
        if (days < 7) { return days + ' days ago'; }
        return then.toLocaleDateString(undefined, { day: 'numeric', month: 'short' });
    }

    function refreshTimes() {
        var els = document.querySelectorAll('#notif-list time[datetime]');
        for (var i = 0; i < els.length; i++) { els[i].textContent = timeAgo(els[i].getAttribute('datetime')); }
    }

    function renderServerFeed(feed) {
        var list = document.getElementById('notif-list');
        var empty = document.getElementById('notif-empty');
        var count = document.getElementById('bell-count');
        var panel = document.getElementById('notif-panel');
        if (!list || !feed || !feed.items) { return; }

        list.textContent = '';
        feed.items.forEach(function (n) {
            var item = document.createElement('li');
            if (!n.read) { item.className = 'is-unread'; }
            var node = item;
            if (n.link) {
                node = document.createElement('a');
                node.href = (document.body.getAttribute('data-ctx') || '') + n.link;
                item.appendChild(node);
            }
            node.textContent = n.message;
            if (n.createdAt) {
                var when = document.createElement('time');
                when.className = 'notif-time';
                when.setAttribute('datetime', n.createdAt);
                when.title = new Date(n.createdAt).toLocaleString();
                when.textContent = timeAgo(n.createdAt);
                node.appendChild(when);
            }
            list.appendChild(item);
            if (n.id > newestId) { newestId = n.id; }
        });
        if (empty) { empty.hidden = feed.items.length > 0; }

        unread = feed.unread || 0;
        if (count) {
            count.textContent = unread > 9 ? '9+' : String(unread);
            count.hidden = unread === 0 || (panel && !panel.hidden);
        }
        if (panel && !panel.hidden) { markServerRead(); }
    }

    function loadNotifications() {
        if (!window.GS || !document.getElementById('bell') || document.hidden) { return; }
        window.GS.api('/api/notifications')
            .then(function (body) { renderServerFeed(body.data); })
            .catch(function () { /* managers and brief outages: the bell just stays as it is */ });
    }

    function markServerRead() {
        if (!window.GS || newestId === 0 || newestId <= markedUpTo) { return; }
        var upTo = newestId;
        window.GS.api('/api/notifications', { method: 'POST', body: { upTo: upTo } })
            .then(function () { markedUpTo = upTo; })
            .catch(function () { /* try again the next time the panel opens */ });
    }

    // ---- start ----

    document.addEventListener('DOMContentLoaded', function () {
        popover('user-btn', 'user-menu');
        popover('bell', 'notif-panel', clearUnread);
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

        loadNotifications();
        setInterval(loadNotifications, NOTIF_POLL_MS);
        setInterval(refreshTimes, 60000);
        document.addEventListener('visibilitychange', loadNotifications);

        // A group event usually comes with a new notification, so look for it right away.
        if (typeof GSEvents !== 'undefined') {
            var bellTimer = null;
            var refetchBell = function () {
                clearTimeout(bellTimer);
                bellTimer = setTimeout(loadNotifications, 300);
            };
            GSEvents.on('group_changed', refetchBell);
            GSEvents.on('reconnected', refetchBell);
        }

        // Live events: show them in the bell. Every typed message with text is listed.
        if (typeof GSEvents !== 'undefined') {
            ['notification', 'echo'].forEach(function (type) {
                GSEvents.on(type, function (message) {
                    if (message && message.message) { addNotification(message.message); }
                });
            });
        }
    });

    window.GSUI = { toast: toast, confirm: confirmDialog, icon: svg };
})();
