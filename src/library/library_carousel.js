// Presentation only. Native actions refer to the scan's original row, even after filtering.
if (location.origin === 'https://library.zaza.invalid') {
    document.addEventListener('keydown', event => {
        if (event.ctrlKey && !event.altKey && !event.shiftKey && event.key.toLowerCase() === 'o' && !document.querySelector('dialog[open]')) {
            const open = document.querySelector('button[data-action=open_rom]');
            if (open) {
                event.preventDefault();
                if (!event.repeat) open.click();
                return;
            }
        }
        const field = document.querySelector('#search');
        if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'f' && field?.offsetWidth && !document.querySelector('dialog[open]')) {
            event.preventDefault();
            field.select();
            field.focus();
            return;
        }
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
        if (event.key === '/' && !event.target.matches('input, select, textarea') && search?.offsetWidth) {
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
            const play = document.querySelector('#archive-nav:not([hidden]) #extract-patch') ?? document.querySelector('#carousel:not([hidden]) .details .controls .game:not([hidden])');
            event.preventDefault();
            if (!event.repeat) play?.click();
        }
    });
    document.addEventListener('DOMContentLoaded', () => {
        const root = document.querySelector('#carousel');
        if (!root) return;
        const source = document.querySelector('#entries');
        const allEntries = [...source.content.children];
        const searchKey = text => text.toLowerCase().normalize('NFD').replace(/\p{M}/gu, '');
        const searchable = entry => searchKey([...entry.children].map(child => child.textContent).join(' '));
        const searchText = new Map(allEntries.map(entry => [entry, searchable(entry)]));
        const title = entry => entry.firstElementChild.textContent;
        const names = new Map(allEntries.map(entry => [entry, title(entry)]));
        const collator = new Intl.Collator(undefined, {sensitivity: 'base', numeric: true});
        // Rank only when the player opens the base picker, using the fingerprints from the scan.
        const basePicker = source.hasAttribute('data-patch-path') ? source.dataset : null;
        if (basePicker) {
            const titleKey = text => searchKey(text.replace(/(?: \([^()]*\))+$/, '')).replace(/[^\p{L}\p{N}]/gu, '');
            const expectedTitle = titleKey(basePicker.baseTitle || '');
            const filenameTitles = new Set();
            for (const path of [basePicker.patchPath, basePicker.releasePath].filter(Boolean)) {
                const stem = path.split('/').pop().replace(/\.[^.]+$/, '');
                filenameTitles.add(titleKey(stem));
                for (const separator of stem.matchAll(/\s+[-–—]\s+|:\s*/g)) {
                    filenameTitles.add(titleKey(stem.slice(0, separator.index)));
                }
            }
            function recommendation(entry) {
                if (entry.dataset.row === basePicker.currentBase) return [5, 'Current base game'];
                if (basePicker.checksum !== undefined) return [4, 'Matches the patch size and CRC32'];
                const key = titleKey(title(entry));
                const sameTitle = key && key === expectedTitle;
                if (basePicker.baseSha1) {
                    if (entry.dataset.hash === basePicker.baseSha1) return [4, 'Exact match for the published base ROM (SHA-1)'];
                    return [sameTitle ? 2 : 0, 'Different fingerprint from the published base · ' + basePicker.expectedRevision];
                }
                if (sameTitle) return [3, 'Matches the published game title · Check the region and revision'];
                if (basePicker.baseTitle) return [0, 'Release lists ' + basePicker.baseTitle];
                if (key && filenameTitles.has(key)) return [2, 'Game title matches the patch or archive filename'];
                if (allEntries.length === 1) return [1, 'Only base ROM in this library · Check compatibility'];
                return [0, ''];
            }
            for (const entry of allEntries) {
                [entry.dataset.basePriority, entry.dataset.baseReason] = recommendation(entry);
            }
        }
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
        let openArchive = null;
        let groups = new Map();
        const folderFor = entry => !openArchive && !custom?.active() && groups.get(entry?.dataset.archive)?.length > 1;
        const archiveTitle = path => path.split('/').pop().replace(/\.(7z|zip|rar)$/i, '');
        const shelfTitle = entry => folderFor(entry) ? archiveTitle(entry.dataset.archive) : names.get(entry);
        const memberMenu = document.querySelector('#archive-members');
        const archiveNav = document.querySelector('#archive-nav');
        // Patch variants often share a long prefix and differ only near the extension.
        function patchOption(name, row, path = name) {
            const option = new Option(name, row);
            if (name.length > 64) {
                const letters = Array.from(name);
                if (letters.length > 64) {
                    option.text = letters.slice(0, 36).join('') + '…' + letters.slice(-27).join('');
                    option.setAttribute('aria-label', name);
                }
            }
            option.title = path;
            return option;
        }
        let lastExtracted = null;
        let revealed = null;
        let outsideFilters = false;
        let extracting = false;
        let loose = new Set();
        function selectPatch() {
            const entry = byRow.get(memberMenu.value);
            memberMenu.title = entry?.dataset.member ?? '';
            index = entries.indexOf(entry);
            const button = get('#extract-patch');
            const present = entry && loose.has(entry.dataset.hash);
            button.disabled = !entry || present || scanning || extracting;
            get('#archive-back').disabled = extracting;
            get('#order-archive').disabled = scanning || extracting || !entry;
            get('#extract-status').textContent = extracting ? 'Extracting…' : present ? 'Already in your library' : scanning ? 'Finishing library scan…' : '';
        }
        globalThis.libraryExtracted = html => {
            extracting = false;
            if (html !== null) {
                const template = document.createElement('template');
                template.innerHTML = html;
                const entry = template.content.firstElementChild;
                lastExtracted = byRow.get(entry.dataset.row) ?? entry;
                if (lastExtracted === entry) registerEntry(entry);
                loose.add(entry.dataset.hash);
            }
            selectPatch();
        };
        function enterArchive(entry) {
            lastExtracted = null;
            openArchive = entry.dataset.archive;
            refresh(entry);
            memberMenu.focus();
        }
        if (memberMenu) {
            document.querySelector('#extract-patch').onclick = () => {
                window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({
                    action: 'extract_patch', row: Number(memberMenu.value)
                }));
                extracting = true;
                selectPatch();
            };
            memberMenu.onchange = selectPatch;
            document.querySelector('#archive-back').onclick = () => {
                const selected = lastExtracted ?? entries[index] ?? groups.get(openArchive)?.[0];
                revealed = lastExtracted;
                openArchive = null;
                refresh(selected);
                (lastExtracted ? titleList : get('#open-archive')).focus();
            };
        }
        function showFamily(entry) {
            const family = get('#family');
            const base = entry.dataset.base ?? entry.dataset.row;
            const hacks = patches.get(base);
            family.replaceChildren();
            family.hidden = !hacks || folderFor(entry) || !!openArchive;
            if (family.hidden) return;
            const seen = new Set();
            for (const member of [byRow.get(base), ...hacks]) {
                if (folderFor(member)) {
                    if (seen.has(member.dataset.archive)) continue;
                    seen.add(member.dataset.archive);
                }
                const button = document.createElement('button');
                const label = document.createElement('small');
                label.textContent = member.dataset.patch === 'yes' ? 'ROM hack' : 'Base game';
                const name = document.createElement('span');
                name.textContent = button.title = shelfTitle(member);
                button.append(label, name);
                button.setAttribute('aria-current', String(member === entry));
                button.onclick = () => {
                    if (folderFor(member)) {
                        search.value = '';
                        if (collection) collection.value = 'all';
                        enterArchive(member);
                        return;
                    }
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
        const titleList = get('#title-list');
        const actions = get('#game-actions');
        const compact = matchMedia('(max-width: 650px)');
        function fitTitles() { titleList.size = compact.matches ? 1 : 16; }
        fitTitles();
        compact.addEventListener('change', fitTitles);
        titleList.onchange = () => show(titleList.selectedIndex);
        const activateTitle = () => get('.main-actions .game:not([hidden])')?.click();
        titleList.ondblclick = activateTitle;
        titleList.onkeydown = event => {
            if (event.key === 'Enter' && titleList.size > 1) {
                event.preventDefault();
                activateTitle();
            }
        };
        document.addEventListener('click', event => {
            if (!actions.contains(event.target) || event.target.closest('button')) actions.open = false;
        });
        actions.onkeydown = event => {
            if (event.key === 'Escape') {
                event.preventDefault();
                actions.open = false;
                actions.querySelector('summary').focus();
            }
        };
        const orderDialog = get('#patch-order');
        const available = get('#order-add-file');
        const ordered = get('#order-files');
        let candidates = [], sequence = [];
        function patchName(entry) {
            return entry.dataset.member || names.get(entry) + '.' + entry.querySelector('small').textContent.split(' ')[0].toLowerCase();
        }
        function updateOrderButtons() {
            const at = ordered.selectedIndex;
            get('#order-up').disabled = at < 1;
            get('#order-down').disabled = at < 0 || at === sequence.length - 1;
            get('#order-remove').disabled = at < 0;
            get('#order-add').disabled = !available.value || sequence.length >= 64;
            get('#order-play').disabled = sequence.length < 2;
        }
        function drawOrder(at) {
            const prompt = new Option('Choose a patch…', '');
            prompt.disabled = true;
            available.replaceChildren(prompt);
            const used = new Set(sequence.map(entry => entry.dataset.hash));
            for (const entry of candidates) {
                if (!used.has(entry.dataset.hash)) available.add(patchOption(patchName(entry), entry.dataset.row));
            }
            available.selectedIndex = 0;
            ordered.replaceChildren();
            sequence.forEach((entry, i) => ordered.add(patchOption((i + 1) + '. ' + patchName(entry), entry.dataset.row)));
            ordered.selectedIndex = at;
            updateOrderButtons();
        }
        function editOrder() {
            const first = entries[index];
            const source = first.dataset.archive;
            const seen = new Set();
            candidates = allEntries.filter(entry => {
                if (entry.dataset.patch !== 'yes' || entry.dataset.archive !== source || seen.has(entry.dataset.hash)) return false;
                seen.add(entry.dataset.hash);
                return true;
            }).sort((a,b) => collator.compare(patchName(a), patchName(b)));
            sequence = [first];
            drawOrder(0);
            orderDialog.showModal();
            available.focus();
        }
        get('#order-archive').onclick = get('#order-loose').onclick = editOrder;
        available.onchange = ordered.onchange = updateOrderButtons;
        get('#order-add').onclick = () => {
            sequence.push(byRow.get(available.value));
            drawOrder(sequence.length - 1);
        };
        function movePatch(step) {
            const at = ordered.selectedIndex;
            [sequence[at], sequence[at + step]] = [sequence[at + step], sequence[at]];
            drawOrder(at + step);
        }
        get('#order-up').onclick = () => movePatch(-1);
        get('#order-down').onclick = () => movePatch(1);
        get('#order-remove').onclick = () => {
            const at = ordered.selectedIndex;
            sequence.splice(at, 1);
            drawOrder(Math.min(at, sequence.length - 1));
        };
        get('#order-cancel').onclick = () => orderDialog.close();
        get('#order-play').onclick = () => {
            const rows = sequence.map(entry => Number(entry.dataset.row));
            orderDialog.close();
            window.webkit.messageHandlers.zaza.postMessage(JSON.stringify({action:'launch_order', rows}));
        };
        const catalogById = new Map(rhdnCatalog.map(row => [String(row[0]), row]));
        const catalogByScreenshot = new Map(rhdnCatalog.map(row => [row[3], row]));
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
            get('#picker-patch').title = get('#picker-patch').textContent = entry.querySelector('strong').textContent;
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
            get('#cover-title').title = get('#cover-title').textContent = entry.querySelector('strong').textContent;
            const options = get('#cover-options');
            options.replaceChildren();
            coverNames(entry).forEach((name, i) => {
                const button = document.createElement('button');
                const img = new Image();
                img.alt = '';
                img.loading = 'lazy';
                img.src = coverUrl(entry.dataset, i);
                const caption = document.createElement('span');
                caption.textContent = button.title = name;
                button.append(img, caption);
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
        function coverSources(data, hack) {
            const included = Array.from({length: Math.min(4, Number(data.covers || 0))}, (_, i) => coverUrl(data, i));
            const sources = [data.chosen === undefined ? null : coverUrl(data, data.chosen), data.localFront, ...included, data.front, data.fallback];
            if (hack) {
                const [, , , screenshot, titleImage] = hack;
                if (titleImage) {
                    const origin = titleImage.startsWith('titles/') ? 'zaza-art://catalog/' : 'https://www.romhacking.net/';
                    sources.push(origin + titleImage);
                }
                sources.push('https://www.romhacking.net/hacks/gba/images/' + screenshot);
            }
            return sources;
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
        const credit = get('#label-credit');
        function loadCart(data) {
            images(cartArt, [data.localLabel, data.localCart, data.catalogLabel, data.cart], img => {
                const fromCatalog = img.src === data.catalogLabel;
                cart.dataset.art = fromCatalog || img.src === data.localLabel ? 'label' : 'scan';
                credit.hidden = !cartridge || !fromCatalog;
                if (fromCatalog) credit.querySelector('small').textContent = 'Photo by ' + data.labelCredit + ' · Game Boy hardware database. Cropped and perspective-corrected. CC BY-SA 4.0 · https://creativecommons.org/licenses/by-sa/4.0/ · ' + data.labelSource;
            });
        }

        function inspect(value) {
            cartridge = value;
            credit.hidden = true;
            credit.open = false;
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

        function matchedHack(data) {
            return catalogById.get(data.rhdn) ?? catalogByScreenshot.get(data.screenshot);
        }
        function coverData(entry) {
            if (!folderFor(entry)) return entry.dataset;
            const members = groups.get(entry.dataset.archive);
            return (members.find(e => e.dataset.chosen || e.dataset.localFront || e.dataset.covers) ??
                members.find(e => matchedHack(e.dataset)) ?? entry).dataset;
        }
        function show(i, direction = 0) {
            index = (i + entries.length) % entries.length;
            const entry = entries[index], data = entry.dataset;
            titleList.selectedIndex = index;
            actions.open = false;
            const folder = folderFor(entry);
            actions.hidden = folder;
            get('#order-loose').hidden = folder || data.patch !== 'yes';
            get('#order-loose').disabled = scanning;
            root.classList.toggle('archive-folder', folder);
            get('#open-archive').hidden = !folder;
            get('#play').hidden = get('#flip').hidden = get('#inspect').hidden = folder;
            if (openArchive) memberMenu.value = data.row;
            showFamily(entry);
            get('#choose-cover').hidden = folder || !data.covers;
            const assigned = catalogById.get(data.rhdn);
            const artwork = coverData(entry);
            const hack = matchedHack(artwork);
            const matchButton = get('#match-hack');
            matchButton.hidden = folder || data.patch !== 'yes';
            matchButton.textContent = assigned ? 'Change RHDN match · ' + assigned[1] : 'Match RHDN entry…';
            matchButton.title = matchButton.textContent;
            const title = shelfTitle(entry);
            const tags = title.match(/(?: \([^()]*\))+$/);
            const displayTitle = tags && !basePicker ? title.slice(0, tags.index) : title;
            get('.identity h2').textContent = displayTitle;
            get('.edge.right b').textContent = get('.flap.top b').textContent = displayTitle;
            const path = entry.querySelector('small').textContent;
            const metadata = tags ? [...tags[0].matchAll(/\(([^()]*)\)/g)].map(match => match[1]) : [];
            get('#description').textContent = folder ? groups.get(data.archive).length + ' patch files' : data.patch === 'yes' || path.includes('/') ? path :
                ['Game Boy Advance', ...metadata].join(' · ');
            if (basePicker) get('#description').textContent = [data.baseReason, path].filter(Boolean).join(' · ');
            if (outsideFilters && entry === revealed) get('#description').textContent += ' · Extracted patch outside current filters';
            get('.identity h2').title = title;
            get('#description').title = path;
            const time = get('#playtime');
            time.hidden = folder || !!basePicker || !data.duration;
            time.textContent = time.hidden ? '' : 'Playtime · ' + data.duration;
            get('#counter').textContent = (index + 1) + ' / ' + entries.length;
            get('.front b').textContent = get('.shell b').textContent = title;
            const resume = get('#continue');
            resume.hidden = folder || !data.session || data.action !== 'launch_game';
            resume.dataset.row = data.row;
            const preview = resume.querySelector('img');
            preview.hidden = true;
            preview.onload = () => { preview.hidden = false; };
            if (!resume.hidden) preview.src = data.session;
            else preview.removeAttribute('src');
            get('#play').classList.toggle('secondary', !resume.hidden);
            get('#play').dataset.action = data.action;
            get('#play').dataset.row = data.row;
            get('#play').textContent = data.action === 'select_base' ? 'Use this base' : 'Play game';
            get('#game-details').hidden = folder || data.action === 'select_base';
            get('#game-details').dataset.row = data.row;
            get('#favorite').hidden = folder || data.action === 'select_base';
            get('#favorite').setAttribute('aria-pressed', String(entry.hasAttribute('data-favorite')));
            const pair = get('.pair');
            pair.hidden = folder || data.patch !== 'yes';
            pair.dataset.row = data.row;
            pair.textContent = data.paired === 'yes' ? 'Change base game…' : 'Choose base game…';
            box.style.width = box.style.height = '100%';
            box.style.removeProperty('--cover-ink');
            const displayFront = () => images(get('.front'), coverSources(artwork, hack), img => {
                // Reuse the decoded front artwork as a soft ink wash behind the fold labels.
                box.style.setProperty('--cover-ink', 'url("' + img.src + '")');
                const aspect = img.naturalWidth / img.naturalHeight;
                box.style.width = Math.min(1, aspect) * 100 + '%';
                box.style.height = Math.min(1, 1 / aspect) * 100 + '%';
            });
            if (hack) image(get('.front'), null);
            else displayFront();
            // Give front covers priority, and skip background loads for titles scrolled past.
            clearTimeout(preloadTimer);
            image(get('.rear'), null);
            credit.hidden = true;
            credit.open = false;
            delete cart.dataset.art;
            image(cartArt, null);
            preloadTimer = setTimeout(() => {
                if (hack) displayFront();
                image(get('.rear'), data.back, null, null, data.localBack);
                if (cartridge) loadCart(data);
            }, 220);
            image(get('.edge.right'), data.spine, null, null, data.localRight);
            image(get('.edge.left'), data.localLeft);
            image(get('.flap.top'), data.localTop);
            image(get('.flap.bottom'), data.localBottom);
            updateNavigation();
            const waitingForBase = scanning && data.patch === 'yes';
            get('#play').disabled = pair.disabled = get('#game-details').disabled = waitingForBase;
            inspect(false);
            if (folder) object.setAttribute('aria-label', 'Open ' + title);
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
                const name = shelfTitle(neighbor);
                button.querySelector('span b').textContent = name;
                button.setAttribute('aria-label', (step > 0 ? 'Next: ' : 'Previous: ') + name);
                const art = coverData(neighbor);
                images(button, coverSources(art, matchedHack(art)));
            }
            get('#prev').disabled = get('#next').disabled = entries.length === 1;
        }

        const search = document.querySelector('#search');
        const collection = document.querySelector('#collection');
        const sort = document.querySelector('#sort');
        const custom = collection && setupCollections(collection, () => entries[index], () => {
            revealed = null;
            refresh(entries[index]);
        });
        function refresh(selected, incremental = false) {
            const query = searchKey(search.value.trim());
            loose = new Set(allEntries.filter(e => e.dataset.patch === "yes" && !e.dataset.archive).map(e => e.dataset.hash));
            groups = new Map();
            for (const entry of allEntries) {
                const key = entry.dataset.archive;
                if (!key) continue;
                if (!groups.has(key)) groups.set(key, []);
                groups.get(key).push(entry);
            }
            outsideFilters = false;
            entries = allEntries.filter(entry => {
                if (openArchive) return entry.dataset.archive === openArchive;
                if (custom && !custom.includes(entry.dataset.hash)) return false;
                if (collection?.value === 'favorites' && !entry.hasAttribute('data-favorite')) return false;
                if (collection?.value === 'played' && Number(entry.dataset.played) <= 0) return false;
                return searchText.get(entry).includes(query);
            });
            if (!openArchive && revealed && !entries.includes(revealed)) {
                entries.push(revealed);
                outsideFilters = true;
            }
            entries.sort((a, b) => (basePicker && (b.dataset.basePriority - a.dataset.basePriority)) ||
                collator.compare(shelfTitle(a), shelfTitle(b)) ||
                (basePicker && collator.compare(a.querySelector('small').textContent, b.querySelector('small').textContent)) ||
                Number(a.dataset.row) - Number(b.dataset.row));
            if (sort?.value === 'reverse') entries.reverse();
            if (sort?.value === 'time') {
                entries.sort((a, b) => Number(b.dataset.playtime || 0) - Number(a.dataset.playtime || 0));
            }
            if (sort?.value === 'recent') {
                entries.sort((a, b) => Number(b.dataset.played) - Number(a.dataset.played));
            }
            if (!openArchive) {
                const representatives = new Map();
                entries = entries.filter(entry => {
                    if (!folderFor(entry)) return true;
                    if (representatives.has(entry.dataset.archive)) return false;
                    representatives.set(entry.dataset.archive, entry);
                    return true;
                });
                selected = representatives.get(selected?.dataset.archive) ?? selected;
            }
            archiveNav.hidden = !openArchive;
            if (openArchive) {
                get('#archive-name').textContent = archiveTitle(openArchive);
                get('#archive-name').title = openArchive;
                get('#archive-count').textContent = entries.length + ' patch files';
                const paths = entries.slice().sort((a,b) => {
                    const pathA = a.dataset.member, pathB = b.dataset.member;
                    return pathA.includes('/') - pathB.includes('/') || collator.compare(pathA, pathB);
                });
                const directories = new Map();
                memberMenu.replaceChildren();
                for (const entry of paths) {
                    const parts = entry.dataset.member.split('/');
                    const name = parts.pop(), dir = parts.join('/');
                    if (dir && !directories.has(dir)) {
                        const group = document.createElement('optgroup');
                        group.title = group.label = dir;
                        memberMenu.append(group);
                        directories.set(dir, group);
                    }
                    (directories.get(dir) ?? memberMenu).append(patchOption(name, entry.dataset.row, entry.dataset.member));
                }
                memberMenu.selectedIndex = 0;
                if (selected && entries.includes(selected)) memberMenu.value = selected.dataset.row;
                clearTimeout(preloadTimer);
                root.hidden = false;
                document.querySelector('#no-matches').hidden = true;
                selectPatch();
                return;
            }
            // Reuse option nodes as progressive batches extend or reorder the title index.
            for (let i = 0; i < entries.length; i++) {
                const label = shelfTitle(entries[i]);
                const option = titleList.options[i];
                if (!option) {
                    const added = new Option(label);
                    added.title = label;
                    titleList.add(added);
                } else if (option.text !== label) {
                    option.title = option.text = label;
                }
            }
            titleList.options.length = entries.length;
            root.hidden = !entries.length;
            const empty = document.querySelector('#no-matches');
            empty.hidden = !!entries.length;
            empty.textContent = query ? 'No matching games.'
                : collection?.value === 'favorites' ? 'Choose Favorite on a game to add it here.'
                : custom?.active() ? 'Add games from Actions → Collections….'
                : collection?.value === 'played' ? 'Games appear here after you open them.'
                : 'No matching games.';
            const at = entries.indexOf(selected);
            if (incremental && at >= 0 && !folderFor(selected) && !root.classList.contains('archive-folder')) {
                index = at;
                titleList.selectedIndex = at;
                updateNavigation();
            } else if (entries.length) show(Math.max(0, at));
            else clearTimeout(preloadTimer);
        }
        search.oninput = () => { revealed = null; refresh(entries[index]); };
        if (sort) sort.onchange = () => refresh();
        if (collection) collection.onchange = () => {
            revealed = null;
            document.querySelector('#edit-collection').hidden = !custom.active();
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
        get('#open-archive').onclick = () => enterArchive(entries[index]);
        object.onclick = event => {
            if (!dragged || event.detail === 0) {
                if (folderFor(entries[index])) enterArchive(entries[index]);
                else inspect(!cartridge);
            }
            dragged = false;
        };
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
            if (event.defaultPrevented || event.isComposing || event.altKey || event.metaKey ||
                event.ctrlKey || event.shiftKey || openArchive || actions.open || root.hidden ||
                !entries.length || document.querySelector('dialog[open]')) return;
            if (event.target === search && event.key === 'ArrowDown') {
                event.preventDefault();
                titleList.focus();
                return;
            }
            // Keep native cursor movement and list paging when a field has focus.
            if (event.target.matches('input,select,textarea') || event.target.isContentEditable) return;
            const last = entries.length - 1;
            const page = Math.max(1, Math.floor(titleList.clientHeight /
                (titleList.options[index]?.offsetHeight || titleList.clientHeight || 1)));
            let next;
            switch (event.key) {
                case 'ArrowLeft': next = index - 1; break;
                case 'ArrowRight': next = index + 1; break;
                case 'Home': next = 0; break;
                case 'End': next = last; break;
                case 'PageUp': next = Math.max(0, index - page); break;
                case 'PageDown': next = Math.min(last, index + page); break;
                default: return;
            }
            event.preventDefault();
            if (last && next !== index) show(next, Math.sign(next - index));
        });
        function registerEntry(entry) {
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
        if (scanning) {
            const ready = () => window.webkit.messageHandlers.zaza.postMessage('{"action":"batch_ready"}');
            globalThis.libraryBatch = (html, finished) => {
                const current = entries[index];
                const template = document.createElement('template');
                template.innerHTML = html;
                for (const entry of template.content.children) {
                    registerEntry(entry);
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
