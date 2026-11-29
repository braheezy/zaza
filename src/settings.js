const {settings, layouts, game, audio_available, launch} = JSON.parse(document.querySelector('#initial').value);
const scope = document.querySelector('#scope');
if (game !== null) {
  scope.add(new Option('This game — ' + game, 'overrides'));
  scope.value = 'overrides';
}
const choices = {
  profile: ['Raw', 'Original GBA', 'GBA SP (AGS-101)'],
  scaling: ['Integer', 'Fractional'],
  filtering: ['Nearest neighbor', 'Bicubic'],
  muted: ['Off', 'On']
};
const channelNames = ['Square 1', 'Square 2', 'Wave', 'Noise', 'Direct Sound A', 'Direct Sound B'];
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
function render() {
  const perGame = scope.value === 'overrides';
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
      render();
    };
  }
  layoutMode.hidden = !perGame;
  layoutMode.value = layouts.overrides === null ? '' : 'custom';
  keyboard.disabled = perGame && layouts.overrides === null;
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
const layoutMode = document.querySelector('#layout-mode');
const keyboard = document.querySelector('#keyboard');
layoutMode.onchange = () => {
  layouts.overrides = layoutMode.value === '' ? null : layouts.defaults;
  render();
};
scope.onchange = render;
render();
document.querySelector('#save').onclick = () => { document.title = 'settings:' + JSON.stringify({settings, layouts}); };
document.querySelector('#cancel').onclick = () => { document.title = 'cancel'; };
for (const pane of document.querySelectorAll('[name=pane]')) {
  pane.onchange = () => {
    for (const section of document.querySelectorAll('section')) section.hidden = section.id !== pane.value;
    document.querySelector('#heading').textContent = pane.parentElement.textContent;
  };
}
let editorRequests = 0;
let editingScope;
keyboard.onclick = () => {
  editingScope = scope.value;
  document.title = 'action:' + ++editorRequests + ':' + layouts[editingScope];
};
function acceptKeyboardLayout(encoded) {
  layouts[editingScope] = encoded;
}
