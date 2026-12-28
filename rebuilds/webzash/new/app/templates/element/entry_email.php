<?php
/**
 * The window that asks where to mail an entry. Opened by the envelopes of entry_copies.
 *
 * @var \App\View\AppView $this
 */
?>
<dialog id="mail-entry" aria-labelledby="mail-entry-title">
    <form>
        <div class="dialog-head">
            <button type="button" class="dialog-close" data-close aria-label="Close">X</button>
            <h2 id="mail-entry-title">Email <span data-fill="type"></span> Entry Number "<span data-fill="number"></span>"</h2>
        </div>
        <div class="notice danger" role="alert" data-problem hidden></div>
        <div data-ask>
            <div class="field email">
                <label for="email">Email to</label>
                <input type="email" name="data[email]" id="email" autocomplete="email">
            </div>
            <div class="buttons">
                <button type="button" class="button" data-send>Send</button>
                <button type="button" class="button quiet" data-close>Close</button>
            </div>
        </div>
        <p class="note" role="status" data-wait hidden>Please wait, sending email...</p>
    </form>
</dialog>
