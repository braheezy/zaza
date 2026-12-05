// Hosted library pages share the controls and change handlers used by the mouse.
(() => {
    let chooser;
    const focusStyle = document.createElement('style');
    focusStyle.textContent = 'body.pad-focus :focus,body.pad-focus label:has(input[type=radio]:focus){outline:2px solid Highlight;outline-offset:2px}';
    document.head.append(focusStyle);
    document.addEventListener('pointerdown', () => document.body.classList.remove('pad-focus'));
    function choose(select) {
        chooser = document.createElement('dialog');
        const list = document.createElement('select');
        list.setAttribute('aria-label', select.getAttribute('aria-label') || select.closest('label')?.firstChild.textContent || 'Choose value');
        for (const option of select.options) {
            if (!option.disabled) list.add(new Option(option.text, option.value));
        }
        if (!list.length) { chooser = null; return; }
        list.size = Math.max(2, Math.min(8, list.length));
        list.value = select.value;
        if (list.selectedIndex < 0) list.selectedIndex = 0;
        chooser.append(list);
        document.body.append(chooser);
        const dialog = chooser;
        function dismiss() {
            if (!dialog.isConnected) return;
            if (dialog.open) dialog.close();
            dialog.remove();
            chooser = null;
            select.focus();
        }
        dialog.onclose = dismiss;
        dialog.oncancel = event => { event.preventDefault(); dismiss(); };
        list.ondblclick = confirm;
        list.onkeydown = e => { if (e.key === 'Enter') { e.preventDefault(); confirm(); } };
        function confirm() {
            select.value = list.value;
            select.dispatchEvent(new Event('change', {bubbles:true}));
            dismiss();
        }
        dialog.showModal();
        list.focus();
    }

    globalThis.dialogGamepad = key => {
        document.body.classList.add('pad-focus');
        const modal = document.querySelector('dialog[open]');
        if (chooser?.open) {
            const list = chooser.querySelector('select');
            if (key === 'b') chooser.dispatchEvent(new Event('cancel', {cancelable:true}));
            else if (key === 'a') list.ondblclick();
            else if (['left','right','up','down'].includes(key)) {
                const step = key === 'left' || key === 'up' ? -1 : 1;
                list.selectedIndex = (list.selectedIndex + step + list.length) % list.length;
            }
            return;
        }
        if (modal?.querySelector('#controller-bindings [aria-pressed=true]')) {
            // A physical press belongs to capture until its assignment is resolved.
            const swap = modal.querySelector('#controller-swap');
            if (!swap.hidden) {
                if (key === 'a') swap.click();
                if (key === 'b') modal.dispatchEvent(new Event('cancel', {cancelable:true}));
            }
            return;
        }
        if (key === 'b') {
            document.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', code:'Escape', cancelable:true}));
            return;
        }
        if (key === 'start') {
            (modal?.querySelector('#controller-done,#keep-editing') ?? document.querySelector('#save,#done'))?.click();
            return;
        }
        const items = [...(modal ?? document).querySelectorAll('button,input,select,summary')]
            .filter(el => !el.matches(':disabled') && el.getClientRects().length);
        if (!items.length) return;
        const at = items.indexOf(document.activeElement);
        const item = items[at];
        if (key === 'a') {
            if (!item) items[0].focus();
            else if (item.tagName === 'SELECT') choose(item);
            else item.click();
        } else if (item?.type === 'range' && (key === 'left' || key === 'right')) {
            if (key === 'left') item.stepDown(); else item.stepUp();
            item.dispatchEvent(new Event('input'));
        } else {
            const step = key === 'up' || key === 'left' ? -1 : 1;
            items[at < 0 ? 0 : (at + step + items.length) % items.length].focus();
        }
    };
})();
