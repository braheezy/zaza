const {appearance, themes, hosted, linux, track_playtime, settings, presets, layouts, controllers, factory_controller, game, audio_available, audio_pane, input_pane, outputs, output_key, launch} = JSON.parse(document.querySelector('#initial').value);
const scope = document.querySelector('#scope');
if (game !== null) {
  scope.add(new Option('This game — ' + game, 'overrides'));
  scope.value = 'overrides';
  document.querySelector('#overrides-tab').hidden = false;
  document.querySelector('#game-name').textContent = game;
}
const choices = {
  run_ahead: ['Off', '1 frame'],
  profile: ['Raw', 'Original GBA', 'GBA SP (AGS-101)'],
  affine_2x: ['Native', '2× affine backgrounds'],
  vsync: ['Off', 'On'],
  power_off_fade: ['Off', 'On'],
  threaded_video: ['Off', 'On'],
  scaling: ['Integer', 'Fractional'],
  filtering: ['Nearest neighbor', 'Bicubic', 'MMPX (2×)'],
  pixel_grid: ['Off', 'Light', 'Strong'],
  sharpness: ['Off', 'Light', 'Strong'],
  audio_latency: ['Balanced (34 ms)', 'Low (24 ms)', 'High (55 ms)'],
  audio_filter: ['Off', 'Light', 'Strong'],
  muted: ['Off', 'On']
};
const channelNames = ['Square 1', 'Square 2', 'Wave', 'Noise', 'Direct Sound A', 'Direct Sound B'];
const graphicsPresets = new Map(presets.map(({label, values}) => [label, values]));
let editorRequests = 0;
function previewDisplay() {
  if (linux && !document.querySelector('#preview')?.open) return;
  document.title = 'action:' + ++editorRequests + ':display:' + JSON.stringify(settings);
}
const preset = document.querySelector('#graphics-preset');
for (const name of graphicsPresets.keys()) preset.add(new Option(name, name));
preset.onchange = () => {
  Object.assign(settings[scope.value], graphicsPresets.get(preset.value));
  previewDisplay();
  preset.value = '';
  render();
};
const volume = document.querySelector('#volume');
const channels = document.querySelector('#channels');
function effective(field) {
  return settings[scope.value][field] ?? settings.defaults[field];
}
function update(field, value) {
  settings[scope.value][field] = value;
}
function describe(field, value) {
  if (field === 'volume') return value + '%';
  if (field === 'muted_channels') {
    const count = channelNames.filter((_, i) => value & (1 << i)).length;
    return count ? count + ' muted' : 'None muted';
  }
  return choices[field][value];
}
const settingNames = {
  run_ahead: 'Run-ahead',
  threaded_video: 'Threaded video',
  power_off_fade: 'LCD power-off fade',
  affine_2x: 'Internal resolution', vsync: 'Vertical sync (VSync)', profile: 'Display profile', scaling: 'Scaling', filtering: 'Filtering', pixel_grid: 'LCD pixel grid', sharpness: 'Sharpness',
  audio_latency: 'Audio buffer', audio_filter: 'Low-pass filter', volume: 'Volume', muted: 'Mute audio', muted_channels: 'Mute channels'
};
function overrideValue(field, value) {
  if (field === 'muted_channels') return channelNames.filter((_, i) => value & (1 << i)).join(', ') || 'None muted';
  return describe(field, value);
}
function resetOverride(field) {
  if (field === 'background') settings.background.overrides = null;
  else if (field === 'keyboard') layouts.overrides = null;
  else if (field === 'controller') controllers.overrides = null;
  else settings.overrides[field] = null;
}
function renderOverrides() {
  const list = document.querySelector('#override-list');
  const items = Object.entries(settings.overrides)
    .filter(([, value]) => value !== null)
    .map(([field, value]) => [field, settingNames[field], overrideValue(field, value)]);
  if (settings.background.overrides !== null)
    items.push(['background', 'Game background', backgroundName(settings.background.overrides)]);
  if (layouts.overrides !== null) {
    const defaults = layouts.defaults.split(',');
    const count = layouts.overrides.split(',').filter((key, i) => key !== defaults[i]).length;
    items.push(['keyboard', 'Keyboard layout', count === 0 ? 'Matches the default layout' :
      count + (count === 1 ? ' binding differs' : ' bindings differ') + ' from the default layout']);
  }
  if (controllers.overrides !== null) {
    const count = controllers.overrides.filter((mask, i) => mask !== controllers.defaults[i]).length;
    items.push(['controller', 'Controller layout', count === 0 ? 'Matches the default layout' :
      count + (count === 1 ? ' binding differs' : ' bindings differ') + ' from the default layout']);
  }
  list.replaceChildren();
  for (const [index, [field, name, value]] of items.entries()) {
    const row = document.createElement('div');
    row.className = 'row';
    const label = document.createElement('div');
    const detail = document.createElement('small');
    detail.textContent = value;
    label.append(name, detail);
    const reset = document.createElement('button');
    reset.textContent = 'Use default';
    reset.setAttribute('aria-label', 'Use default for ' + name);
    reset.onclick = () => {
      resetOverride(field);
      if (displayFields.has(field)) previewDisplay();
      render();
      (list.children[Math.min(index, list.children.length - 1)]?.querySelector('button') ??
        document.querySelector('#save')).focus();
    };
    row.append(label, reset);
    list.append(row);
  }
  list.hidden = items.length === 0;
  document.querySelector('#inherited').hidden = items.length !== 0;
  document.querySelector('#reset-all').hidden = items.length === 0;
}
document.querySelector('#reset-all').onclick = () => {
  for (const field of Object.keys(settings.overrides)) resetOverride(field);
  resetOverride('background');
  resetOverride('keyboard');
  resetOverride('controller');
  previewDisplay();
  render();
  document.querySelector('#save').focus();
};
const displayFields = new Set([...document.querySelectorAll('#display [data-field]')].map(el => el.dataset.field));
displayFields.add('background');
displayFields.delete('power_off_fade');
displayFields.delete('threaded_video'); // Scheduling changes take effect on save.
if (launch.threaded_video) document.querySelector('#video-hint').textContent = 'Forced on by --threaded-video for this launch.';
const backgroundSelect = document.querySelector('#background');
function backgroundName(path) {
  return path ? path.split('/').pop() : 'Plain black';
}
function setBackground(path) {
  settings.background[scope.value] = path;
  previewDisplay();
  render();
}
document.querySelector('#choose-background').onclick = () => {
  document.title = 'action:' + ++editorRequests + ':background';
};
backgroundSelect.onchange = () => setBackground(backgroundSelect.value === 'inherit' ? null : backgroundSelect.value);
function render() {
  if (!document.querySelector('#overrides').hidden) renderOverrides();
  const perGame = scope.value === 'overrides';
  const path = settings.background[scope.value];
  backgroundSelect.replaceChildren();
  if (perGame) backgroundSelect.add(new Option('Use default (' + backgroundName(settings.background.defaults) + ')', 'inherit'));
  backgroundSelect.add(new Option('Plain black', ''));
  if (path) backgroundSelect.add(new Option(backgroundName(path), path));
  backgroundSelect.value = path ?? 'inherit';
  backgroundSelect.title = path ?? settings.background.defaults;
  for (const select of document.querySelectorAll('[data-field], [data-mode]')) {
    const field = select.dataset.field ?? select.dataset.mode;
    select.replaceChildren();
    if (perGame) select.add(new Option('Use default (' + describe(field, settings.defaults[field]) + ')', ''));
    if (select.dataset.mode) {
      select.hidden = !perGame;
      select.add(new Option('Customize for this game', 'custom'));
      select.value = perGame && settings.overrides[field] === null ? '' : 'custom';
    } else {
      choices[field].forEach((label, i) => select.add(new Option(label, i)));
      select.value = settings[scope.value][field] ?? '';
    }
    select.onchange = () => {
      update(field, select.value === '' ? null : select.value === 'custom' ? effective(field) : Number(select.value));
      if (displayFields.has(field)) previewDisplay();
      render();
    };
  }
  volume.value = effective('volume');
  document.querySelector('#level').value = volume.value + '%';
  volume.disabled = perGame && settings.overrides.volume === null;
  channels.disabled = perGame && settings.overrides.muted_channels === null;
  Array.from(channels.querySelectorAll('input')).forEach((input, i) => {
    input.checked = Boolean(effective('muted_channels') & (1 << i));
  });
}
volume.oninput = () => {
  update('volume', Number(volume.value));
  document.querySelector('#level').value = volume.value + '%';
};
channelNames.forEach((name, i) => {
  const label = document.createElement('label');
  const input = document.createElement('input');
  input.type = 'checkbox';
  input.onchange = () => update('muted_channels', effective('muted_channels') ^ (1 << i));
  label.append(input, ' ' + name);
  channels.append(label);
});
const outputDevice = document.querySelector('#audio-output');
function updateOutputs(devices, selected = outputDevice.value) {
  outputDevice.replaceChildren(new Option('System default', ''));
  for (const device of devices) outputDevice.add(new Option(device.name, device.key));
  if (selected && !devices.some(device => device.key === selected)) {
    const missing = new Option('Saved device (disconnected)', selected);
    missing.disabled = true;
    outputDevice.add(missing);
  }
  outputDevice.value = selected;
}
updateOutputs(outputs, output_key);
document.querySelector('#audio-controls').hidden = !audio_available;
document.querySelector('#no-audio').hidden = audio_available;
const flags = [];
if (launch.volume !== null) flags.push('volume ' + launch.volume + '%');
if (launch.muted !== null) flags.push('mute ' + (launch.muted ? 'on' : 'off'));
if (flags.length && audio_available) {
  const note = document.querySelector('#launch');
  note.textContent = 'Launch override: ' + flags.join(', ') + '.';
  note.hidden = false;
}
scope.onchange = render;
render();
const trackPlaytime = document.querySelector('#track-playtime');
trackPlaytime.checked = track_playtime;
const themeSelect = document.querySelector('#appearance');
const builtins = new Map([['system', 'Follow System'], ['light', 'Light'], ['dark', 'Dark']]);
for (const name of themes) themeSelect.add(new Option(builtins.get(name) ?? name, name));
themeSelect.value = appearance;
themeSelect.onchange = () => {
  document.title = 'action:' + ++editorRequests + ':appearance:' + themeSelect.value;
};
function draft() {
  return JSON.stringify({appearance: themeSelect.value, settings, layouts, controllers, track_playtime: trackPlaytime.checked, output_key: outputDevice.value});
}
const initialDraft = draft();
const leaveEditor = document.querySelector('#leave-editor');
const back = document.querySelector('#settings-back');
const paneTitle = document.querySelector('#pane-title');
if (hosted) {
  back.hidden = paneTitle.hidden = false;
  back.textContent = game === null ? '← Library' : '← Game Details';
  paneTitle.textContent = 'Display';
  if (game === null) {
    scope.hidden = true;
    document.querySelector('header h1').textContent = 'Default settings';
  }
}
if (hosted || linux) {
  back.onclick = () => {
    if (draft() === initialDraft) document.querySelector('#cancel').click();
    else if (!leaveEditor.open) leaveEditor.showModal();
  };
  document.querySelector('#keep-editing').onclick = () => leaveEditor.close();
  document.querySelector('#discard').onclick = () => {
    leaveEditor.close();
    document.querySelector('#cancel').click();
  };
}
document.querySelector('#save').onclick = () => { document.title = 'settings:' + draft(); };
document.querySelector('#cancel').onclick = () => { document.title = 'cancel'; };
for (const pane of document.querySelectorAll('[name=pane]')) {
  pane.onchange = () => {
    for (const section of document.querySelectorAll('section')) section.hidden = section.id !== pane.value;
    document.title = pane.value === 'audio' ? 'live:0' : 'Settings';
    const reviewing = pane.value === 'overrides';
    scope.hidden = reviewing || pane.value === 'library' || (hosted && game === null);
    paneTitle.textContent = pane.parentElement.textContent.trim();
    document.querySelector('#game-name').hidden = !reviewing;
    if (reviewing) renderOverrides();
  };
}
if (audio_pane) {
  document.querySelector('[name=pane][value=audio]').click();
  outputDevice.focus();
}
document.addEventListener('keydown', event => {
  if (event.isComposing || event.defaultPrevented) return;
  if (event.altKey || event.shiftKey) return;
  if (event.ctrlKey && !(linux && event.key === 'Enter')) return;
  if (document.querySelector('dialog[open]:not(#leave-editor):not(#controller-editor)')) return;
  if (leaveEditor.open) {
    if (event.key === 'Escape') { event.preventDefault(); leaveEditor.close(); }
    return;
  }
  if (controllerEditor.open) {
    if (event.key === 'Escape' && !event.metaKey) {
      event.preventDefault();
      if (!event.repeat && controllerEditor.dispatchEvent(new Event('cancel', {cancelable: true}))) {
        controllerEditor.close();
      }
    }
    return;
  }
  if (event.key === 'Escape' && !event.metaKey) {
    event.preventDefault();
    if (!event.repeat) (hosted || linux ? back : document.querySelector('#cancel')).click();
  } else if (event.key === 'Enter' && (event.metaKey || (linux && event.ctrlKey))) {
    event.preventDefault();
    if (!event.repeat) document.querySelector('#save').click();
  }
});
