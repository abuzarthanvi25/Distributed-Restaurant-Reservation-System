/* Sign in / register: password visibility toggle and a busy state on submit. */
document.addEventListener('DOMContentLoaded', function () {
    'use strict';

    Array.prototype.forEach.call(document.querySelectorAll('[data-toggle-password]'), function (button) {
        var input = document.getElementById(button.getAttribute('data-toggle-password'));
        button.addEventListener('click', function () {
            var show = input.type === 'password';
            input.type = show ? 'text' : 'password';
            button.setAttribute('aria-label', show ? 'Hide password' : 'Show password');
            button.querySelector('use').setAttribute('href', show ? '#i-eye-off' : '#i-eye');
        });
    });

    Array.prototype.forEach.call(document.querySelectorAll('form[data-busy-form]'), function (form) {
        form.addEventListener('submit', function () {
            if (!form.checkValidity()) { return; }
            var submit = form.querySelector('button[type="submit"]');
            // Defer so the browser still includes the form data, then block double submits.
            setTimeout(function () { submit.classList.add('is-loading'); submit.disabled = true; }, 0);
        });
    });
});
