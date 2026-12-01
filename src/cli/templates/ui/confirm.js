// hx-confirm asked in <ConfirmDialog /> instead of the browser's own box.
document.addEventListener('htmx:confirm', (event) => {
    const { ctx, question = ctx?.confirm, issueRequest, dropRequest } = event.detail;
    const dialog = document.getElementById('confirm-dialog');
    if (!question || !dialog) return;

    event.preventDefault();
    dialog.querySelector('#confirm-question').textContent = question;
    dialog.returnValue = 'no';
    dialog.addEventListener('close', () => {
        if (dialog.returnValue === 'yes') issueRequest(true); else dropRequest?.();
    }, { once: true });
    dialog.showModal();
});
