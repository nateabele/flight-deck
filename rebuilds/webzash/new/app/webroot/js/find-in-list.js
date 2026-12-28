'use strict';

// Long choice lists (select.find-in-list) get a field to type a part of the name in. The list
// itself stays in the form, hidden, and carries the choice.
(() => {
    let made = 0;

    const enhance = (select) => {
        const id = `find-${++made}`;
        const field = document.createElement('input');
        const list = document.createElement('ul');
        Object.assign(field, { type: 'text', autocomplete: 'off', id });
        for (const [name, value] of Object.entries({
            role: 'combobox', 'aria-autocomplete': 'list', 'aria-expanded': 'false', 'aria-controls': `${id}-list`,
            'aria-label': select.getAttribute('aria-label') ?? select.labels[0]?.textContent ?? 'Choose',
        })) {
            field.setAttribute(name, value);
        }
        Object.assign(list, { id: `${id}-list`, className: 'found', hidden: true });
        list.setAttribute('role', 'listbox');
        const box = document.createElement('div');
        box.className = 'finder';
        for (const label of select.labels) {
            label.htmlFor = id;
        }
        select.before(box);
        box.append(field, select);
        select.hidden = true;
        // Outside the table, which would cut the list off.
        document.body.append(list);

        const chosen = () => select.selectedOptions[0]?.text.trim() ?? '';
        let shown = [];
        let at = -1;

        const mark = (to) => {
            shown[at]?.item.setAttribute('aria-selected', 'false');
            at = to;
            const now = shown[at];
            now?.item.setAttribute('aria-selected', 'true');
            now?.item.scrollIntoView({ block: 'nearest' });
            if (now) {
                field.setAttribute('aria-activedescendant', now.item.id);
            } else {
                field.removeAttribute('aria-activedescendant');
            }
        };

        const close = () => {
            list.hidden = true;
            field.setAttribute('aria-expanded', 'false');
            field.value = chosen();
            mark(-1);
        };

        const choose = (option) => {
            const changed = select.value !== option.value;
            select.value = option.value;
            close();
            if (changed) {
                select.dispatchEvent(new Event('change', { bubbles: true }));
            }
        };

        /** Shows what matches, each under its headings; everything when nothing is typed. */
        const open = (typed) => {
            const wanted = typed.trim().toLowerCase();
            const items = [];
            let headings = [];
            shown = [];
            for (const option of select.options) {
                const depth = option.text.length - option.text.trimStart().length;
                const item = document.createElement('li');
                item.textContent = option.text.trim();
                item.style.paddingInlineStart = `${0.6 + depth * 0.3}rem`;
                if (option.disabled) {
                    item.className = 'heading';
                    headings = [...headings.filter((one) => one.depth < depth), { depth, item }];
                    continue;
                }
                if (!item.textContent.toLowerCase().includes(wanted)) {
                    continue;
                }
                headings = headings.filter((one) => one.depth < depth);
                items.push(...headings.filter((one) => !items.includes(one.item)).map((one) => one.item), item);
                item.id = `${id}-${shown.length}`;
                item.setAttribute('role', 'option');
                item.addEventListener('mousedown', (event) => {
                    event.preventDefault();
                    choose(option);
                });
                shown.push({ item, option });
            }
            if (shown.length === 0) {
                items.push(Object.assign(document.createElement('li'), { className: 'heading', textContent: 'No results found' }));
            }
            list.replaceChildren(...items);
            const place = field.getBoundingClientRect();
            const below = window.innerHeight - place.bottom;
            Object.assign(list.style, {
                insetInlineStart: `${place.left}px`, minWidth: `${place.width}px`,
                top: below > 200 || below > place.top ? `${place.bottom + 2}px` : '',
                bottom: below > 200 || below > place.top ? '' : `${window.innerHeight - place.top + 2}px`,
            });
            list.hidden = false;
            field.setAttribute('aria-expanded', 'true');
            mark(wanted === '' ? shown.findIndex((one) => one.option.selected) : shown.length ? 0 : -1);
        };

        field.addEventListener('focus', () => field.select());
        field.addEventListener('click', () => { if (list.hidden) { open(''); } });
        field.addEventListener('input', () => open(field.value));
        field.addEventListener('blur', close);
        field.addEventListener('keydown', (event) => {
            if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
                event.preventDefault();
                if (list.hidden) {
                    open('');
                } else if (shown.length) {
                    mark((at + (event.key === 'ArrowDown' ? 1 : -1) + shown.length) % shown.length);
                }
            } else if (event.key === 'Enter' && !list.hidden) {
                event.preventDefault();
                if (shown[at]) {
                    choose(shown[at].option);
                }
            } else if (event.key === 'Escape' && !list.hidden) {
                event.stopPropagation();
                close();
            }
        });
        window.addEventListener('scroll', (event) => { if (!list.hidden && !list.contains(event.target)) { close(); } }, true);
        window.addEventListener('resize', close);
        close();
    };

    const enhanceIn = (part) => part.querySelectorAll('select.find-in-list').forEach(enhance);
    // Pages that add fields later say so with an 'added' event.
    document.addEventListener('added', (event) => enhanceIn(event.detail));
    enhanceIn(document);
})();
