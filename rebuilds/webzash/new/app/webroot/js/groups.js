'use strict';

// Only the parts of Incomes (3) and Expenses (4) go to gross or net profit.
const parent = document.getElementById('GroupParentId');
if (parent) {
    const show = () => { document.getElementById('AffectsGross').hidden = !['3', '4'].includes(parent.value); };
    parent.addEventListener('change', show);
    show();
}
