// The same controls and change handlers serve the desktop toolbar and the gamepad.
if (location.origin === 'https://library.zaza.invalid') {
    const keyColumns = 8;
    const keyLabels = [..."ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.'/&:+", 'Space', 'Delete', 'Clear', 'Cancel', 'Search'];

    function applySearch(dialog) {
        const search = document.querySelector('#search');
        search.value = dialog.querySelector('input').value;
        dialog.close();
        search.dispatchEvent(new Event('input'));
    }

    function openSearch(dialog) {
        const query = dialog.querySelector('input');
        const keys = dialog.querySelector('#pad-keys');
        if (!keys.childElementCount) {
            for (const label of keyLabels) {
                const button = document.createElement('button');
                button.textContent = label;
                button.onclick = () => {
                    switch (label) {
                        case 'Search': applySearch(dialog); break;
                        case 'Cancel': dialog.close(); break;
                        case 'Clear': query.value = ''; break;
                        case 'Delete': query.value = [...query.value].slice(0, -1).join(''); break;
                        case 'Space': query.value += ' '; break;
                        default: query.value += label.toLowerCase();
                    }
                };
                keys.append(button);
            }
        }
        query.value = document.querySelector('#search').value;
        dialog.showModal();
        keys.firstElementChild.focus();
    }

    function keyboardCommand(command, dialog) {
        if (command === 'back') return dialog.close();
        if (command === 'start') return applySearch(dialog);
        const buttons = [...dialog.querySelectorAll('#pad-keys button')];
        const at = buttons.indexOf(document.activeElement);
        if (command === 'play') {
            if (at >= 0) buttons[at].click();
            else buttons[0].focus();
            return;
        }
        if (!['previous', 'next', 'up', 'down'].includes(command)) return;
        const index = Math.max(0, at);
        const column = index % keyColumns;
        const rowStart = index - column;
        let next;
        if (command === 'previous' || command === 'next') {
            const step = command === 'next' ? 1 : -1;
            next = rowStart + (column + step + keyColumns) % keyColumns;
        } else {
            const step = command === 'down' ? keyColumns : -keyColumns;
            next = (index + step + buttons.length) % buttons.length;
        }
        buttons[next].focus();
    }

    document.addEventListener('pointerdown', () => document.body.classList.remove('using-gamepad'));
    globalThis.libraryController = command => {
        document.body.classList.add('using-gamepad');
        const modal = document.querySelector('dialog[open]');
        if (modal) {
            if (modal.id === 'patch-order') {
                const controls = [...modal.querySelectorAll('button:enabled,select:enabled')];
                const current = document.activeElement;
                if (command === 'back') modal.close();
                else if (command === 'play' && current.tagName === 'BUTTON') current.click();
                else if (command === 'start') modal.querySelector('#order-play').click();
                else if (['next','previous'].includes(command) && current.tagName === 'SELECT' && current.length) {
                    const step = command === 'next' ? 1 : -1;
                    const options = [...current.options].filter(o => !o.disabled);
                    if (!options.length) return;
                    const at = options.indexOf(current.selectedOptions[0]);
                    const next = at < 0 ? (step > 0 ? 0 : options.length - 1) : (at + step + options.length) % options.length;
                    current.selectedIndex = options[next].index;
                    current.dispatchEvent(new Event('change'));
                } else if (['up','down','next','previous','play'].includes(command)) {
                    const step = ['up','previous'].includes(command) ? -1 : 1;
                    controls[(controls.indexOf(current) + step + controls.length) % controls.length].focus();
                }
            } else if (modal.id === 'collection-editor') {
                const items = [...modal.querySelectorAll('input:enabled,button:enabled')].filter(el => el.getClientRects().length);
                if (command === 'back' || command === 'start') modal.close();
                else if (command === 'play') document.activeElement.click();
                else if (items.length && ['up','down','previous','next'].includes(command))
                    items[(items.indexOf(document.activeElement) + (['up','previous'].includes(command) ? -1 : 1) + items.length) % items.length].focus();
            } else if (modal.id === 'library-menu') {
                const buttons = [...modal.querySelectorAll('button:enabled:not([hidden])')];
                if (command === 'back' || command === 'menu') modal.close();
                else if (command === 'play') document.activeElement.click();
                else if (['up','down','previous','next'].includes(command))
                    buttons[(buttons.indexOf(document.activeElement) + (['up','previous'].includes(command) ? -1 : 1) + buttons.length) % buttons.length].focus();
            } else if (modal.id === 'pad-search') keyboardCommand(command, modal);
            else if (command === 'back') modal.close();
            return;
        }
        if (command === 'menu') {
            const menu = document.querySelector('#library-menu');
            if (!menu) return;
            if (document.querySelector('#archive-nav:not([hidden])')) {
                document.querySelector('#order-archive').click();
                return;
            }
            const order = document.querySelector('#carousel:not([hidden]) #order-loose:not([hidden]):enabled');
            const orderButton = menu.querySelector('#menu-order');
            orderButton.hidden = !order;
            orderButton.onclick = () => { menu.close(); order.click(); };
            const details = document.querySelector('#carousel:not([hidden]) #game-details:not([hidden]):enabled');
            const detailButton = menu.querySelector('#menu-details');
            detailButton.disabled = !details;
            detailButton.onclick = () => { menu.close(); details.click(); };
            const collections = menu.querySelector('#menu-collections');
            collections.hidden = !details;
            collections.onclick = () => { menu.close(); document.querySelector('#game-collections').click(); };
            menu.querySelector('#menu-settings').onclick = () => { menu.close(); document.querySelector('[data-action=settings]').click(); };
            menu.showModal();
            menu.querySelector('button:enabled:not([hidden])').focus();
            return;
        }
        if (command === 'back') {
            const back = document.querySelector('#archive-nav:not([hidden]) #archive-back, button[data-action=back]');
            if (back) back.click();
            else window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({ action: 'close' }));
            return;
        }
        const list = document.querySelector('#archive-nav:not([hidden]) #archive-members');
        if (list) {
            if (['up','down','previous','next'].includes(command)) {
                const step = command === 'up' || command === 'previous' ? -1 : 1;
                list.selectedIndex = Math.max(0, Math.min(list.length - 1, list.selectedIndex + step));
                list.dispatchEvent(new Event('change'));
                list.focus();
            } else if (command === 'play' || command === 'start') document.querySelector('#extract-patch').click();
            return;
        }
        if (command === 'down') {
            if (document.querySelector('button[data-action=choose_folder]'))
                window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({ action: 'choose_folder_controller' }));
            return;
        }
        if (command === 'up') {
            const dialog = document.querySelector('#pad-search');
            if (dialog) openSearch(dialog);
            return;
        }
        if (command === 'collection' || command === 'sort') {
            const select = document.getElementById(command);
            if (select) {
                select.selectedIndex = (select.selectedIndex + 1) % select.options.length;
                select.dispatchEvent(new Event('change'));
            }
            return;
        }
        const shelf = document.querySelector('#carousel:not([hidden])');
        if (command === 'start' && shelf?.querySelector('#continue:not([hidden])')) {
            shelf.querySelector('#play').click();
            return;
        }
        const selector = { previous: '#prev', next: '#next', play: '.details .controls .game:not([hidden])', start: '.details .controls .game:not([hidden])', favorite: '#favorite:not([hidden])' }[command];
        if (selector) shelf?.querySelector(selector)?.click();
    };
}
