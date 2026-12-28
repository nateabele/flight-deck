'use strict';

// Only Postgres has schemas: for other databases the field is emptied and put away.
const kind = document.getElementById('WzsetupDbDatasource');
const schema = document.getElementById('WzsetupDbSchema');
const showSchema = () => {
    const needed = kind.value === 'Database/Postgres';
    schema.closest('.field').hidden = !needed;
    if (!needed) {
        schema.value = '';
    }
};
kind.addEventListener('change', showSchema);
showSchema();
