'use strict';

/*
 * A calendar under text fields that take a date. App\Books\Dates::picker() writes the attributes:
 *   data-date                 how the date is written: dd-M-yy, M-dd-yy or yy-M-dd (yy is the whole year)
 *   data-date-from            id of a choice whose value ends in |dd-M-yy, when the person chooses how
 *   data-first, data-last     the days that can be chosen, as 2026-04-05
 *   data-after, data-before   ids of fields whose date this one may not cross
 * Fields that scripts add later work too. Keys: arrow down opens it, Ctrl + arrows walk through the
 * days, Page Up and Page Down through the months, Enter takes the day, Escape closes it. Anything
 * may still be typed.
 */
(() => {
    const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
    const STEPS = { ArrowLeft: -1, ArrowRight: 1, ArrowUp: -7, ArrowDown: 7 };
    const box = document.createElement('div');
    let field = null; // the field the calendar is open for
    let shown = null; // the day that is marked
    let walked = false; // whether the keys moved the mark

    const day = (year, month, date) => new Date(Date.UTC(year, month, date));
    const move = (from, days) => day(from.getUTCFullYear(), from.getUTCMonth(), from.getUTCDate() + days);
    const moveMonths = (from, months) => {
        const last = day(from.getUTCFullYear(), from.getUTCMonth() + months + 1, 0);
        return day(last.getUTCFullYear(), last.getUTCMonth(), Math.min(from.getUTCDate(), last.getUTCDate()));
    };
    const same = (a, b) => a !== null && b !== null && a.getTime() === b.getTime();
    const today = () => { const now = new Date(); return day(now.getFullYear(), now.getMonth(), now.getDate()); };
    const isoDay = (text) => (/^\d{4}-\d\d-\d\d$/.test(text ?? '') ? new Date(`${text}T00:00:00Z`) : null);

    const formatOf = (input) => {
        const chooser = document.getElementById(input.dataset.dateFrom ?? '');
        return chooser ? chooser.value.split('|')[1] : input.dataset.date;
    };
    const write = (date, format) => format.split('-').map((part) => ({
        dd: String(date.getUTCDate()).padStart(2, '0'),
        M: MONTHS[date.getUTCMonth()].slice(0, 3),
        yy: String(date.getUTCFullYear()),
    })[part]).join('-');
    const read = (text, format) => {
        const parts = text.trim().split('-');
        const found = {};
        format.split('-').forEach((name, i) => { found[name] = parts[i] ?? ''; });
        const month = MONTHS.findIndex((name) => name.slice(0, 3).toLowerCase() === (found.M ?? '').toLowerCase());
        if (parts.length !== 3 || month < 0 || !/^\d{1,2}$/.test(found.dd) || !/^\d{4}$/.test(found.yy)) {
            return null;
        }
        const date = day(Number(found.yy), month, Number(found.dd));
        return date.getUTCMonth() === month ? date : null;
    };
    const dateIn = (id) => {
        const other = document.getElementById(id ?? '');
        return other && other.value !== '' ? read(other.value, formatOf(other)) : null;
    };

    // Between which days one can choose now. A filled neighbour takes the place of the outer limit.
    const limits = () => [
        dateIn(field.dataset.after) ?? isoDay(field.dataset.first),
        dateIn(field.dataset.before) ?? isoDay(field.dataset.last),
    ];
    const within = (date) => {
        const [first, last] = limits();
        if (first && date < first) { return first; }
        return last && date > last ? last : date;
    };

    const button = (text, label, disabled, act) => {
        const made = document.createElement('button');
        made.type = 'button';
        made.textContent = text;
        made.setAttribute('aria-label', label);
        made.disabled = disabled;
        made.tabIndex = -1;
        made.addEventListener('click', act);
        return made;
    };

    const draw = () => {
        const year = shown.getUTCFullYear();
        const month = shown.getUTCMonth();
        const [first, last] = limits();
        const chosen = read(field.value, formatOf(field));
        const head = document.createElement('div');
        const title = document.createElement('strong');
        title.textContent = `${MONTHS[month]} ${year}`;
        title.setAttribute('aria-live', 'polite');
        head.append(
            button('\u2039', 'Previous month', first !== null && day(year, month, 0) < first, () => go(moveMonths(shown, -1))),
            title,
            button('\u203a', 'Next month', last !== null && day(year, month + 1, 1) > last, () => go(moveMonths(shown, 1))),
        );
        const table = document.createElement('table');
        const names = table.createTHead().insertRow();
        for (const name of ['Su', 'Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa']) {
            const cell = document.createElement('th');
            cell.textContent = name;
            names.append(cell);
        }
        const body = table.createTBody();
        for (let date = move(day(year, month, 1), -day(year, month, 1).getUTCDay()); date.getUTCMonth() === month || date < day(year, month, 1);) {
            const row = body.insertRow();
            for (let i = 0; i < 7; i++, date = move(date, 1)) {
                const cell = row.insertCell();
                if (date.getUTCMonth() !== month) { continue; }
                const it = date;
                const made = button(String(it.getUTCDate()), write(it, 'dd-M-yy'), (first !== null && it < first) || (last !== null && it > last), () => take(it));
                made.classList.toggle('today', same(it, today()));
                made.classList.toggle('marked', same(it, shown));
                if (same(it, chosen)) { made.setAttribute('aria-current', 'date'); }
                cell.append(made);
            }
        }
        box.replaceChildren(head, table);
    };

    const go = (date) => { shown = within(date); draw(); };

    const place = () => {
        const at = field.getBoundingClientRect();
        const below = window.innerHeight - at.bottom;
        const top = below < box.offsetHeight + 8 && at.top > box.offsetHeight + 8 ? at.top - box.offsetHeight - 4 : at.bottom + 4;
        box.style.top = `${top + window.scrollY}px`;
        box.style.left = `${Math.max(8, Math.min(at.left, window.innerWidth - box.offsetWidth - 8)) + window.scrollX}px`;
    };
    const open = (input) => {
        if (field === input || input.disabled || input.readOnly) { return; }
        field = input;
        walked = false;
        shown = within(read(field.value, formatOf(field)) ?? today());
        draw();
        // Inside an open dialog window, which covers everything outside it.
        (field.closest('dialog') ?? document.body).append(box);
        place();
    };
    const close = () => { field = null; box.remove(); };
    const take = (date) => {
        const input = field;
        input.value = write(date, formatOf(input));
        close();
        input.dispatchEvent(new Event('input', { bubbles: true }));
        input.dispatchEvent(new Event('change', { bubbles: true }));
        input.focus();
        close();
    };

    box.className = 'calendar';
    box.setAttribute('role', 'dialog');
    box.setAttribute('aria-label', 'Choose a date');
    // The field keeps the focus, so that one can type on.
    box.addEventListener('mousedown', (event) => event.preventDefault());

    document.addEventListener('focusin', (event) => {
        if (event.target.matches('input[data-date], input[data-date-from]')) { open(event.target); } else if (!box.contains(event.target)) { close(); }
    });
    document.addEventListener('mousedown', (event) => {
        if (event.target === document.activeElement && event.target.matches('input[data-date], input[data-date-from]')) { open(event.target); } else if (!box.contains(event.target) && event.target !== field) { close(); }
    });
    document.addEventListener('input', (event) => {
        const typed = event.target === field ? read(field.value, formatOf(field)) : null;
        if (typed) { go(typed); }
    });
    document.addEventListener('keydown', (event) => {
        if (field === null) {
            if (event.key === 'ArrowDown' && event.target.matches('input[data-date], input[data-date-from]')) { open(event.target); event.preventDefault(); }
            return;
        }
        const step = STEPS[event.key];
        if (event.key === 'Escape' || event.key === 'Tab') {
            close();
        } else if (event.key === 'Enter' && walked) {
            event.preventDefault();
            take(shown);
        } else if (step !== undefined && (event.ctrlKey || event.metaKey)) {
            event.preventDefault();
            walked = true;
            go(move(shown, step));
        } else if (event.key === 'PageUp' || event.key === 'PageDown') {
            event.preventDefault();
            walked = true;
            go(moveMonths(shown, event.key === 'PageUp' ? -1 : 1));
        }
    });
    window.addEventListener('resize', close);
})();
