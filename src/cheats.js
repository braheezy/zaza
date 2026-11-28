const list = document.querySelector('section');
function add(entry) {
  const row = document.querySelector('template').content.firstElementChild.cloneNode(true);
  row.querySelector('[type=checkbox]').checked = entry.enabled;
  row.querySelector('[type=text]').value = entry.name;
  row.querySelector('textarea').value = entry.code;
  row.querySelector('.remove').onclick = () => row.remove();
  list.appendChild(row);
  return row;
}
for (const entry of JSON.parse(document.querySelector('#initial').value)) add(entry);
document.querySelector('#add').onclick = () => add({name:'',code:'',enabled:true}).querySelector('[type=text]').focus();
document.querySelector('#cancel').onclick = () => document.title = 'cancel';
document.querySelector('#save').onclick = () => {
  const entries = Array.from(list.children, row => ({
    name:row.querySelector('[type=text]').value.trim(),format:'codebreaker',
    enabled:row.querySelector('[type=checkbox]').checked,code:row.querySelector('textarea').value.trim()
  }));
  document.title = 'cheats:' + JSON.stringify(entries);
};
