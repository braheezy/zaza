// Presentation only. Native actions refer to the scan's original row, even after filtering.
if (location.origin === 'https://library.zaza.invalid') {
    document.addEventListener('keydown', event => {
        if (event.defaultPrevented || event.isComposing || event.metaKey || event.ctrlKey ||
            event.altKey || event.shiftKey) return;
        const dialog = document.querySelector('dialog[open]');
        if (dialog) {
            if (event.key === 'Escape') {
                event.preventDefault();
                if (!event.repeat) dialog.close();
            }
            return;
        }
        const search = document.querySelector('#search');
        if (event.key === '/' && !event.target.matches('input, select, textarea') && search) {
            event.preventDefault();
            search.focus();
            search.select();
        } else if (event.key === 'Escape') {
            event.preventDefault();
            if (event.repeat) return;
            if (search && event.target === search && search.value) {
                search.value = '';
                search.dispatchEvent(new Event('input'));
            } else {
                globalThis.libraryController('back');
            }
        } else if (event.key === 'Enter' && (event.target === document.body || event.target === search)) {
            const play = document.querySelector('#carousel:not([hidden]) #play');
            event.preventDefault();
            if (!event.repeat) play?.click();
        }
    });
    document.addEventListener('DOMContentLoaded', () => {
        const root = document.querySelector('#carousel');
        if (!root) return;
        const allEntries = [...document.querySelector('#entries').content.children];
        const searchKey = text => text.toLowerCase().normalize('NFD').replace(/\p{M}/gu, '');
        const searchable = entry => searchKey([...entry.children].map(child => child.textContent).join(' '));
        const searchText = new Map(allEntries.map(entry => [entry, searchable(entry)]));
        const title = entry => entry.firstElementChild.textContent;
        const names = new Map(allEntries.map(entry => [entry, title(entry)]));
        const collator = new Intl.Collator(undefined, {sensitivity: 'base', numeric: true});
        const status = document.querySelector('#scan-status');
        let scanning = !!status;
        const byRow = new Map(allEntries.map(entry => [entry.dataset.row, entry]));
        const patches = new Map();
        for (const entry of allEntries) {
            if (!entry.hasAttribute('data-base')) continue;
            const base = entry.dataset.base;
            if (!patches.has(base)) patches.set(base, []);
            patches.get(base).push(entry);
        }
        function showFamily(entry) {
            const family = get('#family');
            const base = entry.dataset.base ?? entry.dataset.row;
            const hacks = patches.get(base);
            family.replaceChildren();
            family.hidden = !hacks;
            if (!hacks) return;
            for (const member of [byRow.get(base), ...hacks]) {
                const button = document.createElement('button');
                const label = document.createElement('small');
                label.textContent = member.dataset.patch === 'yes' ? 'ROM hack' : 'Base game';
                button.append(label, member.querySelector('strong').textContent);
                button.setAttribute('aria-current', String(member === entry));
                button.onclick = () => {
                    if (!entries.includes(member)) {
                        search.value = '';
                        if (collection) collection.value = 'all';
                        refresh(member);
                    } else {
                        show(entries.indexOf(member));
                    }
                    get('#family [aria-current=true]').focus();
                };
                family.append(button);
            }
        }
        let entries = allEntries;
        const get = selector => root.querySelector(selector);
        const catalogById = new Map(rhdnCatalog.map(row => [String(row[0]), row]));
        const picker = get('#hack-picker'), query = get('#hack-query'), results = get('#hack-results');
        function filterHacks() {
            const terms = query.value.toLowerCase().trim().split(/\s+/);
            results.replaceChildren();
            for (const [id, title, base] of rhdnCatalog) {
                const label = title + ' — ' + base + ' (#' + id + ')';
                if (!terms.every(term => label.toLowerCase().includes(term))) continue;
                results.add(new Option(label, String(id)));
            }
            results.selectedIndex = results.length ? 0 : -1;
            get('#hack-empty').hidden = results.length > 0;
            get('#use-match').disabled = !results.length;
        }
        get('#match-hack').onclick = () => {
            const entry = entries[index];
            const current = catalogById.get(entry.dataset.rhdn);
            query.value = current ? String(current[0]) : '';
            get('#picker-patch').textContent = entry.querySelector('strong').textContent;
            get('#clear-match').hidden = !current;
            filterHacks();
            if (current) results.value = String(current[0]);
            picker.showModal();
            query.select();
        };
        function assign(id) {
            const entry = entries[index];
            window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({
                action: 'assign_rhdn', row: Number(entry.dataset.row), id
            }));
            for (const other of allEntries) {
                if (other.dataset.hash === entry.dataset.hash) other.dataset.rhdn = String(id);
            }
            picker.close();
            show(index);
        }
        query.oninput = filterHacks;
        get('#clear-match').onclick = () => assign(0);
        get('#use-match').onclick = () => { if (results.value) assign(Number(results.value)); };
        get('#cancel-match').onclick = () => picker.close();
        const coverPicker = get('#cover-picker');
        function coverNames(entry) {
            return [...entry.querySelector('.cover-names').content.children].map(item => item.textContent);
        }
        function chooseCover(i) {
            const entry = entries[index];
            const name = coverNames(entry)[i];
            window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({
                action: 'choose_cover', row: Number(entry.dataset.row), id: i + 1
            }));
            for (const other of allEntries) {
                if (other.dataset.hash !== entry.dataset.hash || !other.dataset.covers) continue;
                const selected = coverNames(other).indexOf(name);
                if (selected >= 0) other.dataset.chosen = String(selected);
                else delete other.dataset.chosen;
            }
            coverPicker.close();
            show(index);
        }
        get('#choose-cover').onclick = () => {
            const entry = entries[index];
            get('#cover-title').textContent = entry.querySelector('strong').textContent;
            const options = get('#cover-options');
            options.replaceChildren();
            coverNames(entry).forEach((name, i) => {
                const button = document.createElement('button');
                const img = new Image();
                img.alt = '';
                img.loading = 'lazy';
                img.src = coverUrl(entry.dataset, i);
                button.append(img, document.createTextNode(name));
                button.setAttribute('aria-pressed', String(entry.dataset.chosen === String(i)));
                button.onclick = () => chooseCover(i);
                options.append(button);
            });
            get('#automatic-cover').disabled = entry.dataset.chosen === undefined;
            coverPicker.showModal();
        };
        get('#automatic-cover').onclick = () => chooseCover(-1);
        get('#cancel-cover').onclick = () => coverPicker.close();
        const object = get('#object');
        const box = get('#box');
        const cart = get('#cart');
        const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
        let index = 0, cartridge = false, yaw = -16, pitch = -6;
        let drag = null, dragged = false, animation = 0, displayedYaw = yaw;

        // Keep recently displayed artwork decoded. WebKit manages the persistent HTTP cache.
        // Budget by decoded pixels as box scans can be much larger than the viewport.
        const recent = new Map();
        const missingScreenshots = new Set();
        const pixelBudget = 8 * 1024 * 1024;
        let pixels = 0, preloadTimer;
        function retain(img) {
            const key = img.dataset.key;
            const size = img.naturalWidth * img.naturalHeight;
            if (!size || size > pixelBudget || recent.has(key)) return;
            recent.set(key, img);
            pixels += size;
            while (pixels > pixelBudget || recent.size > 12) {
                const [first, oldest] = recent.entries().next().value;
                recent.delete(first);
                pixels -= oldest.naturalWidth * oldest.naturalHeight;
            }
        }

        function image(face, url, fallback, loaded, local) {
            return images(face, [local, url, fallback], loaded);
        }

        function images(face, sources, loaded) {
            const candidates = [...new Set(sources.filter(url => url && !missingScreenshots.has(url)))];
            const key = candidates.join(' ');

            const old = face.querySelector('img');
            if (old && old.dataset.key === key) {
                if (old.naturalWidth && loaded) loaded(old);
                return;
            }
            if (old) {
                old.remove();
                old.onload = old.onerror = null;
                if (old.naturalWidth) retain(old);
                else old.removeAttribute('src');
            }
            if (!key) return;
            const img = recent.get(key) || new Image();
            if (recent.delete(key)) pixels -= img.naturalWidth * img.naturalHeight;
            img.dataset.key = key;
            img.alt = '';
            img.draggable = false;
            img.decoding = 'async';
            const [first, ...alternatives] = candidates;
            img.onerror = () => {
                if (img.src.startsWith('https://www.romhacking.net/')) missingScreenshots.add(img.src);
                if (alternatives.length) img.src = alternatives.shift();
                else img.remove();
            };
            img.onload = loaded ? () => loaded(img) : null;
            face.append(img);
            if (img.naturalWidth) { if (loaded) loaded(img); }
            else img.src = first;
        }

        function coverUrl(data, i) { return 'zaza-art://library/' + data.row + '/cover-' + i; }
        function coverSources(data, screenshot) {
            const included = Array.from({length: Math.min(4, Number(data.covers || 0))}, (_, i) => coverUrl(data, i));
            return [data.chosen === undefined ? null : coverUrl(data, data.chosen), data.localFront, ...included, data.front, data.fallback, screenshot];
        }

        function pose(animate) {
            const model = cartridge ? cart : box;
            cancelAnimationFrame(animation);
            const from = displayedYaw, start = performance.now();
            function draw(now) {
                const t = animate && !reducedMotion.matches ? Math.min(1, (now - start) / 260) : 1;
                displayedYaw = from + (yaw - from) * (1 - (1 - t) ** 3);
                model.style.transform = 'rotateX(' + pitch + 'deg) rotateY(' + displayedYaw + 'deg)';
                const front = Math.cos(displayedYaw * Math.PI / 180) >= 0;
                get('.front').style.visibility = front ? 'visible' : 'hidden';
                get('.rear').style.visibility = front ? 'hidden' : 'visible';
                if (t < 1) animation = requestAnimationFrame(draw);
            }
            draw(start);
        }

        const cartArt = get('.cart-art');
        function loadCart(data) {
            images(cartArt, [data.localLabel, data.localCart, data.cart], img => {
                cart.dataset.art = img.src === data.localLabel ? 'label' : 'scan';
            });
        }

        function inspect(value) {
            cartridge = value;
            box.hidden = value;
            cart.hidden = !value;
            const label = value ? 'View box' : 'View cartridge';
            object.setAttribute('aria-label', label);
            get('#inspect').textContent = label;
            get('#flip').textContent = value ? 'Flip cartridge' : 'Flip box';
            yaw = value ? -14 : -16;
            pitch = -6;
            if (value) loadCart(entries[index].dataset);
            pose(false);
        }

        function show(i, direction = 0) {
            index = (i + entries.length) % entries.length;
            const entry = entries[index], data = entry.dataset;
            showFamily(entry);
            get('#choose-cover').hidden = !data.covers;
            const assigned = catalogById.get(data.rhdn);
            const screenshot = assigned ? 'https://www.romhacking.net/hacks/gba/images/' + assigned[3] : data.screenshot;
            const matchButton = get('#match-hack');
            matchButton.hidden = data.patch !== 'yes';
            matchButton.textContent = assigned ? 'Change RHDN match · ' + assigned[1] : 'Match RHDN entry…';
            const title = entry.querySelector('strong').textContent;
            const tags = title.match(/(?: \([^()]*\))+$/);
            const displayTitle = tags ? title.slice(0, tags.index) : title;
            get('h2').textContent = displayTitle;
            get('.edge.right b').textContent = get('.flap.top b').textContent = displayTitle;
            const path = entry.querySelector('small').textContent;
            const metadata = tags ? [...tags[0].matchAll(/\(([^()]*)\)/g)].map(match => match[1]) : [];
            get('#description').textContent = data.patch === 'yes' || path.includes('/') ? path :
                ['Game Boy Advance', ...metadata].join(' · ');
            get('h2').title = path;
            get('#counter').textContent = (index + 1) + ' / ' + entries.length;
            get('.front b').textContent = get('.shell b').textContent = title;
            get('#play').dataset.action = data.action;
            get('#play').dataset.row = data.row;
            get('#play').textContent = data.action === 'select_base' ? 'Use this base' : 'Play game';
            get('#game-details').hidden = data.action === 'select_base';
            get('#game-details').dataset.row = data.row;
            get('#favorite').hidden = data.action === 'select_base';
            get('#favorite').setAttribute('aria-pressed', String(entry.hasAttribute('data-favorite')));
            const pair = get('.pair');
            pair.hidden = data.patch !== 'yes';
            pair.dataset.row = data.row;
            pair.textContent = data.paired === 'yes' ? 'Change base game…' : 'Choose base game…';
            box.style.width = box.style.height = '100%';
            box.style.removeProperty('--cover-ink');
            const displayFront = () => images(get('.front'), coverSources(data, screenshot), img => {
                // Reuse the decoded front artwork as a soft ink wash behind the fold labels.
                box.style.setProperty('--cover-ink', 'url("' + img.src + '")');
                const aspect = img.naturalWidth / img.naturalHeight;
                box.style.width = Math.min(1, aspect) * 100 + '%';
                box.style.height = Math.min(1, 1 / aspect) * 100 + '%';
            });
            if (screenshot) image(get('.front'), null);
            else displayFront();
            // Give front covers priority, and skip background loads for titles scrolled past.
            clearTimeout(preloadTimer);
            image(get('.rear'), null);
            delete cart.dataset.art;
            image(cartArt, null);
            preloadTimer = setTimeout(() => {
                if (screenshot) displayFront();
                image(get('.rear'), data.back, null, null, data.localBack);
                loadCart(data);
            }, 220);
            image(get('.edge.right'), data.spine, null, null, data.localRight);
            image(get('.edge.left'), data.localLeft);
            image(get('.flap.top'), data.localTop);
            image(get('.flap.bottom'), data.localBottom);
            updateNavigation();
            const waitingForBase = scanning && data.patch === 'yes';
            get('#play').disabled = pair.disabled = get('#game-details').disabled = waitingForBase;
            inspect(false);
            if (direction && !reducedMotion.matches) object.animate([
                { translate: (direction * 36) + 'px', opacity: .65 }, { translate: '0px', opacity: 1 }
            ], { duration: 200, easing: 'ease-out' });
        }

        function updateNavigation() {
            get('#counter').textContent = (index + 1) + ' / ' + entries.length;
            for (const [selector, step] of [['.previous', -1], ['.next', 1]]) {
                const button = get(selector);
                button.hidden = entries.length === 1 || (entries.length === 2 && step === -1);
                if (button.hidden) continue;
                const neighbor = entries[(index + step + entries.length) % entries.length];
                const name = neighbor.querySelector('strong').textContent;
                button.querySelector('span').textContent = name;
                button.setAttribute('aria-label', (step > 0 ? 'Next: ' : 'Previous: ') + name);
                images(button, coverSources(neighbor.dataset));
            }
            get('#prev').disabled = get('#next').disabled = entries.length === 1;
        }

        const search = document.querySelector('#search');
        const collection = document.querySelector('#collection');
        const sort = document.querySelector('#sort');
        function refresh(selected, incremental = false) {
            const query = searchKey(search.value.trim());
            entries = allEntries.filter((entry, i) => {
                if (collection?.value === 'favorites' && !entry.hasAttribute('data-favorite')) return false;
                if (collection?.value === 'played' && Number(entry.dataset.played) <= 0) return false;
                return searchText.get(entry).includes(query);
            });
            entries.sort((a, b) => collator.compare(names.get(a), names.get(b)) || Number(a.dataset.row) - Number(b.dataset.row));
            if (sort?.value === 'reverse') entries.reverse();
            if (sort?.value === 'recent') {
                entries.sort((a, b) => Number(b.dataset.played) - Number(a.dataset.played));
            }
            root.hidden = !entries.length;
            const empty = document.querySelector('#no-matches');
            empty.hidden = !!entries.length;
            empty.textContent = query ? 'No matching games.'
                : collection?.value === 'favorites' ? 'Choose Favorite on a game to add it here.'
                : collection?.value === 'played' ? 'Games appear here after you open them.'
                : 'No matching games.';
            const at = entries.indexOf(selected);
            if (incremental && at >= 0) {
                index = at;
                updateNavigation();
            } else if (entries.length) show(Math.max(0, at));
            else clearTimeout(preloadTimer);
        }
        search.oninput = () => refresh(entries[index]);
        if (sort) sort.onchange = () => refresh();
        if (collection) collection.onchange = () => {
            if (collection.value === 'played') sort.value = 'recent';
            refresh();
        };
        get('#favorite').onclick = () => {
            const entry = entries[index];
            const favorite = !entry.hasAttribute('data-favorite');
            window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({
                action: favorite ? 'add_favorite' : 'remove_favorite', row: Number(entry.dataset.row)
            }));
            for (const other of allEntries) {
                if (other.dataset.hash === entry.dataset.hash) other.toggleAttribute('data-favorite', favorite);
            }
            refresh(entry);
            if (root.hidden) collection.focus();
        };

        get('#prev').onclick = get('.previous').onclick = () => show(index - 1, -1);
        get('#next').onclick = get('.next').onclick = () => show(index + 1, 1);
        get('#flip').onclick = () => { yaw += 180; pose(true); };
        get('#inspect').onclick = () => inspect(!cartridge);
        object.onclick = event => { if (!dragged || event.detail === 0) inspect(!cartridge); dragged = false; };
        object.onpointerdown = event => {
            if (!event.isPrimary || event.button !== 0) return;
            drag = { x: event.clientX, y: event.clientY, yaw, pitch };
            dragged = false;
            object.setPointerCapture(event.pointerId);
        };
        object.onpointermove = event => {
            if (!drag || !event.isPrimary) return;
            const dx = event.clientX - drag.x, dy = event.clientY - drag.y;
            if (!dragged && Math.hypot(dx, dy) < 4) return;
            dragged = true;
            yaw = drag.yaw + dx * .9;
            pitch = Math.max(-65, Math.min(65, drag.pitch - dy * .6));
            pose(false);
        };
        object.onlostpointercapture = () => { drag = null; };
        document.addEventListener('keydown', event => {
            if (document.querySelector('dialog[open]') || event.target.matches('input,select') || !entries.length) return;
            if (event.altKey || event.metaKey || event.ctrlKey) return;
            if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
                event.preventDefault();
                if (entries.length > 1) {
                    const step = event.key === 'ArrowLeft' ? -1 : 1;
                    show(index + step, step);
                }
            }
        });
        if (scanning) {
            const ready = () => window.webkit.messageHandlers.zaza.postMessage('{"action":"batch_ready"}');
            globalThis.libraryBatch = (html, finished) => {
                const current = entries[index];
                const template = document.createElement('template');
                template.innerHTML = html;
                for (const entry of template.content.children) {
                    const row = entry.dataset.row;
                    const old = byRow.get(row);
                    if (old) {
                        allEntries[Number(row)] = entry;
                        searchText.delete(old);
                        names.delete(old);
                    } else {
                        allEntries.push(entry);
                    }
                    byRow.set(row, entry);
                    searchText.set(entry, searchable(entry));
                    names.set(entry, title(entry));
                    if (entry.hasAttribute('data-base')) {
                        const base = entry.dataset.base;
                        if (!patches.has(base)) patches.set(base, []);
                        patches.get(base).push(entry);
                    }
                }
                scanning = !finished;
                status.hidden = finished;
                status.textContent = allEntries.length + ' found · Checking game folder…';
                const selected = current && byRow.get(current.dataset.row);
                refresh(selected, current === selected && !(finished && (selected?.dataset.patch === 'yes' || patches.has(selected?.dataset.row))));
                if (scanning && !entries.length && !search.value && collection.value === 'all') document.querySelector('#no-matches').hidden = true;
                if (finished && !allEntries.length) document.querySelector('#no-matches').textContent = 'No games found. Choose a folder containing GBA ROMs, patches, or archives.';
                if (!finished) ready();
            };
            root.hidden = true;
            ready();
        } else refresh();
    }, { once: true });
}
