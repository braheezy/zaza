const [restore, swap, cancel, save] = ["restore", "swap", "cancel", "save"].map(id => document.getElementById(id));
const controls = [...document.querySelectorAll('.control')];
const status = document.createElement('p');
status.id = 'status';
status.setAttribute('role', 'status');
document.body.append(status, document.querySelector('footer'));
let target, conflict;
const message = 'Select a button, then press its new key.';
const digits = 'zero one two three four five six seven eight nine'.split(' ');
const names = {ArrowLeft:'left', ArrowRight:'right', ArrowUp:'up', ArrowDown:'down',
  ShiftLeft:'left_shift', ShiftRight:'right_shift', Enter:'enter', Space:'space',
  Minus:'minus', Equal:'equal', BracketLeft:'left_bracket', BracketRight:'right_bracket',
  Backslash:'backslash', Semicolon:'semicolon', Quote:'apostrophe', Comma:'comma',
  Period:'period', Slash:'slash', Backquote:'grave', Backspace:'backspace'};
function physical(code) {
  if (/^Key[A-Z]$/.test(code)) return code.slice(3).toLowerCase();
  if (/^Digit[0-9]$/.test(code)) return digits[Number(code.slice(5))];
  if (/^F([1-9]|1[0-9]|2[0-4])$/.test(code)) return code.toLowerCase();
  return names[code];
}
function label(key) {
  if (key === 'none') return 'Unassigned';
  const symbols = {left:'←', right:'→', up:'↑', down:'↓', left_shift:'L Shift', right_shift:'R Shift',
    left_bracket:'[',right_bracket:']',semicolon:';',apostrophe:"'",comma:',',period:'.',slash:'/',minus:'−',equal:'=',backslash:'\\',grave:'`'};
  return symbols[key] ?? (digits.includes(key) ? String(digits.indexOf(key)) : key.length === 1 ? key.toUpperCase() : key[0].toUpperCase()+key.slice(1));
}
function render(text = message) {
  for (const button of controls) {
    const {name,key} = button.dataset;
    const caption = document.createElement('small');
    caption.textContent = name.toUpperCase();
    button.replaceChildren(caption, document.createTextNode(label(key)));
    button.setAttribute('aria-label', name + ', ' + label(key));
    button.classList.toggle('active', button === target);
  }
  status.textContent = text;
  swap.hidden = !conflict;
}
function finish() { target = conflict = null; render(); }
for (const button of controls) button.onclick = () => {
  target = button; conflict = null; button.focus();
  render('Press a key for ' + button.dataset.name.toUpperCase() + (button.hasAttribute('data-optional') ? '. Delete clears it. Escape cancels.' : ', or Escape to cancel.'));
};
document.addEventListener('keydown', event => {
  if (event.code === 'Tab') {
    event.preventDefault();
    if (!conflict) finish();
    const items = [...controls, restore, ...(!swap.hidden ? [swap] : []), cancel, save];
    const i = items.indexOf(document.activeElement);
    items[(i + (event.shiftKey ? -1 : 1) + items.length) % items.length].focus();
    return;
  }
  if (conflict && event.code === 'Escape') {
    event.preventDefault(); target.focus(); finish(); return;
  }
  if (!target && event.code === 'Escape') {
    event.preventDefault();
    if (!event.repeat) cancel.click();
    return;
  }
  if (!target || conflict) return;
  event.preventDefault();
  if (event.repeat) return;
  if (event.code === 'Escape') { finish(); return; }
  if (target.hasAttribute('data-optional') && (event.code === 'Delete' || event.code === 'Backspace') && !event.metaKey && !event.ctrlKey && !event.altKey) {
    target.dataset.key = 'none'; finish(); return;
  }
  const key = physical(event.code);
  if (!key || event.metaKey || event.altKey || event.ctrlKey || reserved.has(key)) {
    render('Choose another key. This key or shortcut is unavailable.'); return;
  }
  conflict = controls.find(button => button !== target && button.dataset.key === key);
  if (conflict && target.dataset.key === 'none' && !conflict.hasAttribute('data-optional')) {
    const owner = conflict.dataset.name.toUpperCase();
    conflict = null;
    render(label(key) + ' is assigned to ' + owner + '. Choose a free key or rebind that button first.');
    return;
  }
  if (conflict) {
    render(label(key) + ' controls ' + conflict.dataset.name.toUpperCase() + '. Swap the two bindings?');
    swap.focus(); return;
  }
  target.dataset.key = key; finish();
});
swap.onclick = () => {
  [target.dataset.key, conflict.dataset.key] = [conflict.dataset.key, target.dataset.key];
  target.focus(); finish();
};
restore.onclick = () => { for (const button of controls) button.dataset.key = button.dataset.default; finish(); };
cancel.onclick = () => { document.title = 'cancel'; };
save.onclick = () => { document.title = 'save:' + controls.map(button => button.dataset.key).join(','); };
render(); controls.find(button => button.dataset.name === 'up').focus();
