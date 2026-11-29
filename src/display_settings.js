const {settings, game} = JSON.parse(document.querySelector('#initial').value);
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
document.querySelector('#save').onclick = () => { document.title = 'settings:' + JSON.stringify(settings); };
document.querySelector('#cancel').onclick = () => { document.title = 'cancel'; };

for (const pane of document.querySelectorAll('[name=pane]')) {
  pane.onchange = () => {
    document.querySelector('#display').hidden = pane.value !== 'display';
    document.querySelector('#input').hidden = pane.value !== 'input';
  };
}
let editorRequests = 0;
document.querySelector('#keyboard').onclick = () => { document.title = 'action:' + ++editorRequests; };
