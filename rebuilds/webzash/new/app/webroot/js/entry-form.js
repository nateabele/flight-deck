'use strict';

// The form of an entry: lines come and go, amounts open on the side that was chosen, both sides
// are added up, and each ledger shows its balance.
const lines = document.querySelector('.entry-lines');
if (lines) {
    const unit = 10 ** Number(lines.dataset.places);
    const inLine = (line, name) => line.querySelector(`[data-${name}]`);
    const amountOf = (line, side) => line.querySelector(`[data-amount="${side}"]`);
    const show = (name, side, text) => { lines.querySelector(`[data-${name}="${side}"]`).textContent = text; };

    // Counted in whole cents, so that 0.10 and 0.20 make 0.30.
    const inUnits = (field) => Math.round((Number.parseFloat(field.value) || 0) * unit);
    const written = (units) => (units / unit).toFixed(Number(lines.dataset.places));

    const addUp = () => {
        const sum = (side) => [...lines.querySelectorAll(`[data-amount="${side}"]`)].reduce((total, field) => total + inUnits(field), 0);
        const debit = sum('D');
        const credit = sum('C');
        show('total', 'D', written(debit));
        show('total', 'C', written(credit));
        show('difference', 'D', debit === credit ? '-' : debit < credit ? written(credit - debit) : '');
        show('difference', 'C', debit > credit ? written(debit - credit) : '');
        for (const row of lines.querySelectorAll('.total')) {
            row.classList.toggle('balanced', debit === credit);
            row.classList.toggle('unbalanced', debit !== credit);
        }
    };

    /** Opens the amount on the chosen side and moves what was typed there. */
    const openAmounts = (line) => {
        const side = inLine(line, 'side').value || 'D';
        const open = amountOf(line, side);
        const closed = amountOf(line, side === 'D' ? 'C' : 'D');
        const hasLedger = Number(inLine(line, 'ledger').value) > 0;
        if (hasLedger && inUnits(open) === 0 && inUnits(closed) !== 0) {
            open.value = closed.value;
        }
        if (!hasLedger) {
            open.value = '';
        }
        closed.value = '';
        open.disabled = !hasLedger;
        closed.disabled = true;
    };

    const showBalance = async (line) => {
        const cell = inLine(line, 'balance');
        const ledger = inLine(line, 'ledger').value;
        cell.textContent = '';
        cell.classList.remove('wrong-value');
        if (!(Number(ledger) > 0)) {
            return;
        }
        try {
            const answer = await fetch(`/ledgers/cl?id=${encodeURIComponent(ledger)}`, { headers: { 'X-Requested-With': 'XMLHttpRequest' } });
            const { cl } = JSON.parse(await answer.text());
            // Another ledger may have been chosen meanwhile.
            if (inLine(line, 'ledger').value === ledger && (cl.dc === 'D' || cl.dc === 'C')) {
                cell.textContent = `${cl.dc === 'D' ? 'Dr' : 'Cr'} ${Number.parseFloat(cl.amount)}`;
                cell.classList.toggle('wrong-value', cl.status === 'neg');
            }
        } catch {
            // Whoever may not see balances gets another page in its place; the cell stays empty.
        }
    };

    const addLine = async (after) => {
        const answer = await fetch(lines.dataset.more, { headers: { 'X-Requested-With': 'XMLHttpRequest' } });
        if (!answer.ok || answer.redirected) {
            window.location.reload(); // signed out meanwhile
            return;
        }
        after.insertAdjacentHTML('afterend', await answer.text());
        const line = after.nextElementSibling;
        openAmounts(line);
        document.dispatchEvent(new CustomEvent('added', { detail: line }));
        inLine(line, 'side').focus();
    };

    const act = (target) => {
        const line = target.closest('.entry-item');
        if (target.closest('[data-add-line]')) {
            addLine(line);
        } else if (target.closest('[data-remove-line]')) {
            const next = line.nextElementSibling;
            line.remove();
            addUp();
            next.querySelector('[data-remove-line], [data-recalculate]')?.focus();
        } else if (target.closest('[data-recalculate]')) {
            addUp();
        }
    };

    lines.addEventListener('click', (event) => act(event.target));
    lines.addEventListener('keydown', (event) => {
        if ((event.key === 'Enter' || event.key === ' ') && event.target.matches('.act')) {
            event.preventDefault();
            act(event.target);
        }
    });
    lines.addEventListener('input', (event) => {
        if (event.target.matches('[data-amount]')) {
            addUp();
        }
    });
    lines.addEventListener('change', (event) => {
        const line = event.target.closest('.entry-item');
        if (event.target.matches('[data-side], [data-ledger]')) {
            openAmounts(line);
            addUp();
        }
        if (event.target.matches('[data-ledger]')) {
            showBalance(line);
        }
    });

    for (const line of lines.querySelectorAll('.entry-item')) {
        openAmounts(line);
        showBalance(line);
    }
    addUp();
}
