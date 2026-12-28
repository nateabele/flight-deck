'use strict';

// Lists several things can be chosen from (select.choose-many): what is chosen stands in the field,
// each with a cross to take it out, and typing a part of a name finds the rest. The list itself
// stays in the form, hidden, and carries the choice.
(() => {
    let made = 0;

    const enhance = (select) => {
        const id = `many-${++made}`;
        const name = select.labels[0]?.textContent ?? 'Choose';
        const box = document.createElement('div');
        const field = document.createElement('input');
        const list = document.createElement('ul');
        box.className = 'many';
        Object.assign(field, { type: 'text', autocomplete: 'off', id });
        Object.assign(list, { id: `${id}-list`, hidden: true });
        list.setAttribute('role', 'listbox');
        list.setAttribute('aria-multiselectable', 'true');
        list.setAttribute('aria-label', name);
        for (const [key, value] of Object.entries({ role: 'combobox', 'aria-autocomplete': 'list', 'aria-expanded': 'false', 'aria-controls': list.id })) {
            field.setAttribute(key, value);
        }
        for (const label of select.labels) {
            label.htmlFor = id;
        }
        select.before(box);
        box.append(field, list);
        select.hidden = true;

        let shown = [];
        let at = -1;

        const mark = (to) => {
            shown[at]?.item.classList.remove('marked');
            at = to;
            const now = shown[at]?.item;
            now?.classList.add('marked');
            now?.scrollIntoView({ block: 'nearest' });
            if (now) { field.setAttribute('aria-activedescendant', now.id); } else { field.removeAttribute('aria-activedescendant'); }
        };

        const drawChosen = () => {
            for (const old of box.querySelectorAll('.chosen')) {
                old.remove();
            }
            for (const option of select.selectedOptions) {
                const text = option.text.trim();
                const pill = document.createElement('span');
                const cross = document.createElement('button');
                pill.className = 'chosen';
                pill.textContent = text;
                cross.type = 'button';
                cross.textContent = '\u00d7';
                cross.setAttribute('aria-label', `Take out ${text}`);
                cross.addEventListener('click', () => { set(option, false); field.focus(); });
                pill.append(cross);
                field.before(pill);
            }
        };

        const close = () => {
            list.hidden = true;
            field.setAttribute('aria-expanded', 'false');
            mark(-1);
        };

        const set = (option, on) => {
            option.selected = on;
            drawChosen();
            field.value = '';
            close();
            select.dispatchEvent(new Event('change', { bubbles: true }));
        };

        /** Shows what matches, each under its headings; everything when nothing is typed. */
        const open = () => {
            const wanted = field.value.trim().toLowerCase();
            const items = [];
            let headings = [];
            shown = [];
            for (const option of select.options) {
                const depth = option.text.length - option.text.trimStart().length;
                const item = document.createElement('li');
                item.textContent = option.text.trim();
                item.style.paddingInlineStart = `${0.6 + depth * 0.3}rem`;
                headings = headings.filter((one) => one.depth < depth);
                if (option.disabled) {
                    item.className = 'heading';
                    headings.push({ depth, item });
                    continue;
                }
                if (!item.textContent.toLowerCase().includes(wanted)) {
                    continue;
                }
                items.push(...headings.map((one) => one.item).filter((one) => !items.includes(one)), item);
                item.id = `${id}-${shown.length}`;
                item.setAttribute('role', 'option');
                item.setAttribute('aria-selected', String(option.selected));
                item.addEventListener('click', () => set(option, !option.selected));
                shown.push({ item, option });
            }
            if (shown.length === 0) {
                items.push(Object.assign(document.createElement('li'), { className: 'heading', textContent: 'No results found' }));
            }
            list.replaceChildren(...items);
            list.hidden = false;
            field.setAttribute('aria-expanded', 'true');
            at = -1;
            mark(wanted === '' || shown.length === 0 ? -1 : 0);
        };

        // The field keeps the focus while something is clicked.
        box.addEventListener('mousedown', (event) => { if (event.target !== field) { event.preventDefault(); } });
        box.addEventListener('click', (event) => {
            if (event.target === box || event.target === field) {
                field.focus();
                if (list.hidden) { open(); } else { close(); }
            }
        });
        field.addEventListener('input', open);
        field.addEventListener('blur', () => { field.value = ''; close(); });
        field.addEventListener('keydown', (event) => {
            if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
                event.preventDefault();
                if (list.hidden) {
                    open();
                } else if (shown.length > 0) {
                    mark((Math.max(at, event.key === 'ArrowDown' ? -1 : 0) + (event.key === 'ArrowDown' ? 1 : -1) + shown.length) % shown.length);
                }
            } else if (event.key === 'Enter' && !list.hidden) {
                event.preventDefault();
                if (shown[at]) { set(shown[at].option, !shown[at].option.selected); }
            } else if (event.key === 'Escape' && !list.hidden) {
                event.stopPropagation();
                close();
            } else if (event.key === 'Backspace' && field.value === '' && select.selectedOptions.length > 0) {
                set([...select.selectedOptions].at(-1), false);
            }
        });
        drawChosen();
    };

    document.querySelectorAll('select.choose-many').forEach(enhance);
})();
