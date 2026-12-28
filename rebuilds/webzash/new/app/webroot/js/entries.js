'use strict';

// Choosing a type of entry shows it at once.
for (const choice of document.querySelectorAll('[data-send-on-change]')) {
    choice.addEventListener('change', () => choice.form.submit());
}

// The print view opens in a small window of its own.
document.addEventListener('click', (event) => {
    const link = event.target.closest('a[data-window]');
    if (link && !event.ctrlKey && !event.metaKey && !event.shiftKey) {
        const opened = window.open(link.href, 'windowname', 'scrollbars=yes,resizable=yes,width=600,height=600');
        if (opened) {
            event.preventDefault();
        }
    }
});

// The envelope beside an entry asks for an address and mails the entry there.
const mail = document.getElementById('mail-entry');
if (mail) {
    const part = (name) => mail.querySelector(`[data-${name}]`);
    const form = mail.querySelector('form');
    let entry = '0';

    const tell = (problem) => {
        part('problem').textContent = problem;
        part('problem').hidden = problem === '';
    };
    const wait = (waiting) => {
        part('ask').hidden = waiting;
        part('wait').hidden = !waiting;
    };

    document.addEventListener('click', (event) => {
        const envelope = event.target.closest('[data-mail-entry]');
        if (envelope) {
            entry = envelope.dataset.mailEntry;
            for (const name of ['type', 'number']) {
                mail.querySelector(`[data-fill="${name}"]`).textContent = envelope.dataset[name];
            }
            tell('');
            wait(false);
            mail.showModal();
            document.getElementById('email').focus();
        }
    });

    const send = async () => {
        wait(true);
        try {
            const answer = await fetch(`/entries/email/${entry}`, {
                method: 'POST',
                headers: { 'X-Requested-With': 'XMLHttpRequest' },
                body: new URLSearchParams(new FormData(form)),
            });
            if (!answer.ok) {
                throw new Error(answer.statusText);
            }
            const said = JSON.parse(await answer.text()); // sent as text/html
            if (said.status === 'success') {
                tell('');
                mail.close();
            } else {
                tell(said.msg);
            }
        } catch {
            tell('Error sending email.');
        }
        wait(false);
    };

    part('send').addEventListener('click', send);
    form.addEventListener('submit', (event) => {
        event.preventDefault();
        send();
    });
    for (const button of mail.querySelectorAll('[data-close]')) {
        button.addEventListener('click', () => mail.close());
    }
}
