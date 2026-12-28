'use strict';

document.addEventListener('click', (event) => {
    const asks = event.target.closest('[data-confirm]');
    if (asks && !window.confirm(asks.dataset.confirm)) {
        event.preventDefault();
        return;
    }
    if (event.target.closest('[data-print]')) {
        window.print();
    }
    const dismiss = event.target.closest('[data-dismiss]');
    if (dismiss) {
        dismiss.closest('.notice').remove();
    }
    const menuButton = event.target.closest('.menu-button');
    if (menuButton) {
        const open = document.getElementById('menu')?.classList.toggle('open') ?? false;
        menuButton.setAttribute('aria-expanded', String(open));
    }
    for (const menu of document.querySelectorAll('details.menu[open]')) {
        if (!menu.contains(event.target)) {
            menu.open = false;
        }
    }
});

document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') {
        for (const menu of document.querySelectorAll('details.menu[open]')) {
            menu.open = false;
        }
    }
    if (event.altKey && !event.ctrlKey && !event.metaKey) {
        // The key's place, not its character: on a Mac alt + a types another letter.
        const shortcut = document.querySelector(`[data-key="${event.code.replace('Key', '').toLowerCase()}"]`);
        if (shortcut) {
            event.preventDefault();
            window.location.href = shortcut.dataset.go;
        }
    }
});

// A choice that makes other fields needless: data-disables has their ids.
for (const choice of document.querySelectorAll('input[data-disables]')) {
    const apply = () => {
        for (const id of choice.dataset.disables.split(' ')) {
            const field = document.getElementById(id);
            if (field) { field.disabled = choice.checked; }
        }
    };
    choice.addEventListener('change', apply);
    apply();
}

// A colour chooser beside each field that takes a colour as six digits (1f5c4d).
for (const field of document.querySelectorAll('input.pick-color')) {
    const chooser = document.createElement('input');
    chooser.type = 'color';
    chooser.setAttribute('aria-label', 'Choose a colour');
    chooser.value = /^[0-9a-f]{6}$/i.test(field.value) ? `#${field.value}` : '#000000';
    chooser.addEventListener('input', () => { field.value = chooser.value.slice(1); });
    field.addEventListener('input', () => { if (/^[0-9a-f]{6}$/i.test(field.value)) { chooser.value = `#${field.value}`; } });
    field.after(chooser);
}
