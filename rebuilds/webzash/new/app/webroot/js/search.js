'use strict';

// The second number is only asked for when searching between two.
for (const range of document.querySelectorAll('[data-range]')) {
    const show = () => {
        for (const part of range.closest('tr').querySelectorAll('[data-second]')) {
            part.hidden = range.value !== '4';
        }
    };
    range.addEventListener('change', show);
    show();
}
