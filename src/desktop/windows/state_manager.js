const dialog = document.querySelector('dialog');
const field = document.querySelector('input');
let action, row;
function edit(kind, index, name) {
  action = kind;
  row = index;
  const removing = kind === 'delete' || kind === 'delete_slot' || kind === 'save_slot';
  field.hidden = removing;
  field.style.display = removing ? 'none' : '';
  field.value = kind === 'rename' ? name : '';
  document.querySelector('label span').textContent = kind === 'save_slot'
    ? 'Replace the state in slot ' + index + '?' : kind === 'delete_slot'
    ? 'Delete the state in slot ' + index + '?' : removing ? 'Delete “' + name + '”?' : 'State name';
  document.querySelector('#accept').textContent = {create:'Save',rename:'Rename',delete:'Delete',delete_slot:'Delete',save_slot:'Replace'}[kind];
  document.querySelector('#error').textContent = '';
  dialog.showModal();
  if (removing) document.querySelector('#cancel').focus();
  else { field.focus(); field.select(); }
}
function send(action,row,name='',replace=false) {
  document.title = 'action:' + JSON.stringify({action,row,name,replace});
}
document.querySelector('#create').onclick = () => edit('create',0,'');
document.querySelector('#done').onclick = () => document.title = 'cancel';
document.querySelector('#cancel').onclick = () => dialog.close();
document.querySelector('form').onsubmit = event => {
  event.preventDefault();
  const name = field.value.trim();
  if (!field.hidden && (!name || new TextEncoder().encode(name).length > 150)) {
    document.querySelector('#error').textContent = 'Enter a name of 1–150 UTF-8 bytes.';
    return;
  }
  send(action,row,name,action === 'save_slot');
};
document.querySelectorAll('article').forEach((item,index) => {
  const name = item.querySelector('strong').textContent;
  const stamp = item.querySelector('time');
  stamp.textContent = new Date(Number(stamp.dataset.ms)).toLocaleString();
  item.querySelector('.load').onclick = () => send('load',index);
  item.querySelector('.rename').onclick = () => edit('rename',index,name);
  item.querySelector('.delete').onclick = () => edit('delete',index,name);
});

for (const slot of document.querySelectorAll('.slot')) {
  const index = Number(slot.dataset.index);
  slot.querySelector('[data-save]')?.addEventListener('click', () => send('save_slot',index));
  slot.querySelector('[data-replace]')?.addEventListener('click', () => edit('save_slot',index,''));
  slot.querySelector('[data-delete]')?.addEventListener('click', () => edit('delete_slot',index,''));
}
document.addEventListener('keydown', event => {
  if (event.key !== 'Escape' || !dialog.open) return;
  event.preventDefault();
  dialog.close();
});
for (const button of document.querySelectorAll('[data-slot]')) {
  button.onclick = () => send('load_slot', Number(button.dataset.slot));
}
