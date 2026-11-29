const {settings, game, audio} = JSON.parse(document.querySelector('#initial').value);
const scope = document.querySelector('#scope');
if (game !== null) {
  scope.add(new Option('This game — ' + game, 'overrides'));
  scope.value = 'overrides';
}
const labels = [['Raw', 'Original GBA', 'GBA SP (AGS-101)'], ['Integer', 'Fractional'], ['Nearest neighbor', 'Bicubic']];
function render() {
  document.querySelectorAll('.row select').forEach((select, i) => {
    select.replaceChildren();
    if (scope.value === 'overrides') select.add(new Option('Use default (' + labels[i][settings.defaults[i]] + ')', ''));
    labels[i].forEach((name, n) => select.add(new Option(name, n)));
    select.value = settings[scope.value][i] ?? '';
    select.onchange = () => { settings[scope.value][i] = select.value === '' ? null : Number(select.value); };
  });
}
scope.onchange = render;
render();
document.querySelector('#save').onclick = () => { document.title = 'settings:' + JSON.stringify({settings, audio}); };
document.querySelector('#cancel').onclick = () => { document.title = 'cancel'; };

for (const pane of document.querySelectorAll('[name=pane]')) {
  pane.onchange = () => {
    document.querySelector('#display').hidden = pane.value !== 'display';
    document.querySelector('#audio').hidden = pane.value !== 'audio';
    document.querySelector('#input').hidden = pane.value !== 'input';
  };
}
let editorRequests = 0;
document.querySelector('#keyboard').onclick = () => { document.title = 'action:' + ++editorRequests; };

if (audio === null) {
  document.querySelector('#audio-controls').hidden = true;
  document.querySelector('#no-audio').hidden = false;
} else {
  const volume = document.querySelector('#volume');
  const level = document.querySelector('#level');
  volume.value = audio.volume;
  level.value = audio.volume + '%';
  volume.oninput = () => {
    audio.volume = Number(volume.value);
    level.value = audio.volume + '%';
  };
  const mute = document.querySelector('#mute');
  mute.checked = audio.muted;
  mute.onchange = () => { audio.muted = mute.checked; };
  ['Square 1', 'Square 2', 'Wave', 'Noise', 'Direct Sound A', 'Direct Sound B'].forEach((name, i) => {
    const label = document.createElement('label');
    const toggle = document.createElement('input');
    toggle.type = 'checkbox';
    const bit = 1 << i;
    toggle.checked = Boolean(audio.muted_channels & bit);
    toggle.onchange = () => {
      audio.muted_channels = toggle.checked ? audio.muted_channels | bit : audio.muted_channels & ~bit;
    };
    label.append(toggle, ' ' + name);
    document.querySelector('#channels').append(label);
  });
}
