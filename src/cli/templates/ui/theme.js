// The person's appearance (system, light or dark) and color scheme, kept in
// this browser and set on <html>, where src/theme.css reads them.
(function () {
    const root = document.documentElement;
    const none = { appearance: 'system', scheme: 'default' };

    function stored(name) {
        try { return localStorage.getItem(name) || none[name]; } catch { return none[name]; }
    }

    function store(name, value) {
        try { localStorage.setItem(name, value); } catch { /* blocked: it lasts for this page */ }
    }

    function apply(name, value) {
        if (value === none[name]) root.removeAttribute('data-' + name);
        else root.setAttribute('data-' + name, value);
    }

    for (const name in none) {
        apply(name, stored(name));
        const select = '[data-' + name + '-select]';

        document.addEventListener('DOMContentLoaded', () => {
            document.querySelectorAll(select).forEach((el) => { el.value = stored(name); });
        });
        document.addEventListener('change', (event) => {
            if (!event.target.matches(select)) return;
            store(name, event.target.value);
            apply(name, event.target.value);
        });
    }
})();
