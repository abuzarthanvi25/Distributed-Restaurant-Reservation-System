/* =========================================
   GatherSeat core helpers (loaded on every signed-in page)
========================================= */

(function () {
    'use strict';

    var csrfMeta = document.querySelector('meta[name="csrf"]');
    var csrf = csrfMeta ? csrfMeta.content : '';
    var ctx = document.body ? document.body.getAttribute('data-ctx') || '' : '';

    /**
     * Calls a JSON API under the app's context path.
     * Resolves with the parsed ApiResponse; rejects with an Error whose message is safe to show.
     * The error also carries status (HTTP code, missing for network errors) and data (the response's data, if any).
     * Non-GET requests automatically carry the CSRF token.
     */
    function api(path, options) {
        var opts = options || {};
        var method = (opts.method || 'GET').toUpperCase();
        var headers = { 'Accept': 'application/json' };
        if (method !== 'GET') {
            headers['X-CSRF-Token'] = csrf;
        }
        if (opts.body !== undefined) {
            headers['Content-Type'] = 'application/json';
        }
        return fetch(ctx + path, {
            method: method,
            headers: headers,
            credentials: 'same-origin',
            body: opts.body === undefined ? undefined : JSON.stringify(opts.body)
        }).catch(function () {
            throw new Error('Could not reach the server. Check your connection and try again.');
        }).then(function (response) {
            if (response.status === 401) {
                window.location.href = ctx + '/index.jsp';
                throw new Error('Please sign in.');
            }
            return response.json().catch(function () {
                throw new Error('Unexpected response from the server.');
            }).then(function (body) {
                if (!response.ok || body.success === false) {
                    var error = new Error(body.message || 'Request failed.');
                    error.status = response.status;
                    error.data = body.data;   // for example {outcome: 'NO_TABLE'}
                    throw error;
                }
                return body;
            });
        });
    }

    window.GS = { api: api, csrf: csrf, ctx: ctx };
})();
