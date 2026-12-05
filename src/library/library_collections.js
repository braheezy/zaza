function setupCollections(filter, selected, refresh) {
    const el = id => document.getElementById(id);
    const dialog = el('collection-editor');
    const list = el('collection-members');
    const input = el('collection-name');
    const form = el('collection-form');
    const submit = form.querySelector('button');
    const edit = el('edit-collection');
    const remove = el('delete-collection');
    const error = el('collection-error');
    const prefix = 'custom:';
    const active = () => filter.value.startsWith(prefix);
    let groups = new Map(), game = null, pending = null, confirming = false;

    function request(op, name, new_name) {
        if (pending) return;
        pending = {op, name, new_name};
        dialog.querySelectorAll('fieldset,input,button').forEach(control => control.disabled = true);
        window.webkit.messageHandlers.zaza.postMessage('collections:' + JSON.stringify({
            op, name, new_name, row: game ? Number(game.dataset.row) : null
        }));
    }
    function draw() {
        list.replaceChildren();
        list.hidden = !game || !groups.size;
        if (game) for (const [name, hashes] of groups) {
            const label = document.createElement('label');
            const box = document.createElement('input');
            box.type = 'checkbox';
            box.checked = hashes.has(game.dataset.hash);
            box.onchange = () => request(box.checked ? 'add' : 'remove', name);
            label.append(box, document.createTextNode(name));
            list.append(label);
        }
    }
    function open(entry) {
        if (pending) return;
        game = entry;
        confirming = false;
        remove.textContent = 'Delete collection…';
        remove.hidden = !!game;
        error.textContent = '';
        el('collection-heading').textContent = game ? 'Collections' : 'Edit collection';
        el('collection-game').textContent = game ? game.querySelector('strong').textContent : '';
        form.querySelector('label').textContent = game ? 'New collection' : 'Collection name';
        submit.textContent = game ? 'Create and add' : 'Rename';
        input.value = game ? '' : filter.value.slice(prefix.length);
        draw();
        dialog.showModal();
        (list.querySelector('input') || input).focus();
    }
    globalThis.libraryCollectionsReply = (snapshot, message) => {
        const change = pending;
        pending = null;
        dialog.querySelectorAll('fieldset,input,button').forEach(control => control.disabled = false);
        if (snapshot) {
            const selectedValue = filter.value;
            const options = el('custom-groups');
            options.replaceChildren();
            groups = new Map(snapshot.sort((a,b) => a.name.localeCompare(b.name))
                .map(group => [group.name, new Set(group.games)]));
            for (const name of groups.keys()) options.append(new Option(name, prefix + name));
            options.hidden = !groups.size;
            filter.value = !message && change?.op === 'rename' ? prefix + change.new_name : selectedValue;
            if (!filter.value) filter.value = 'all';
            edit.hidden = !active();
            refresh();
        }
        error.textContent = message || '';
        if (!dialog.open) return;
        if (!message && ['rename','delete'].includes(change?.op)) {
            dialog.close();
            filter.focus();
        } else {
            draw();
            if (!message && change?.op === 'create') input.value = '';
            const toggled = [...list.querySelectorAll('label')].find(label => label.textContent === change?.name);
            (toggled?.querySelector('input') || input).focus();
        }
    };
    form.onsubmit = event => {
        event.preventDefault();
        const name = input.value.trim();
        if (!name) { input.focus(); return; }
        if (game) request('create', name);
        else request('rename', filter.value.slice(prefix.length), name);
    };
    remove.onclick = () => {
        if (confirming) request('delete', filter.value.slice(prefix.length));
        else { confirming = true; remove.textContent = 'Confirm deletion'; error.textContent = 'Games will stay in your library.'; }
    };
    el('collections-done').onclick = () => dialog.close();
    dialog.onclose = () => { game = null; if (filter.offsetWidth && el('carousel').hidden) filter.focus(); };
    for (const id of ['game-collections','archive-collections']) {
        el(id).hidden = false;
        el(id).onclick = () => { if (selected()) open(selected()); };
    }
    edit.onclick = () => open(null);
    request('list');
    return {active, includes: hash => !active() || groups.get(filter.value.slice(prefix.length))?.has(hash)};
}
