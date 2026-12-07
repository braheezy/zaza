const list = document.querySelector('section');
function add(entry) {
  const row = document.querySelector('template').content.firstElementChild.cloneNode(true);
  row.querySelector('[type=checkbox]').checked = entry.enabled;
  row.querySelector('[type=text]').value = entry.name;
  const format = row.querySelector('select');
  const code = row.querySelector('textarea');
  format.value = entry.format || 'codebreaker';
  format.onchange = () => { code.placeholder = format.value === 'codebreaker' ? 'XXXXXXXX YYYY' : 'XXXXXXXX YYYYYYYY'; };
  format.onchange();
  code.value = entry.code;
  row.querySelector('.remove').onclick = () => row.remove();
  list.appendChild(row);
  return row;
}
const catalog = [];
for (const entry of JSON.parse(document.querySelector('#initial').value)) {
  if (!entry.catalog_id) { add(entry); continue; }
  document.querySelector('#available').hidden = false;
  const label = document.createElement('label');
  const toggle = document.createElement('input');
  toggle.type = 'checkbox';
  toggle.checked = entry.enabled;
  toggle.onchange = () => { entry.enabled = toggle.checked; };
  label.append(toggle, ' ' + entry.name);
  document.querySelector('#choices').append(label);
  catalog.push(entry);
}
document.querySelector('#add').onclick = () => add({name:'',code:'',enabled:true}).querySelector('[type=text]').focus();
document.querySelector('#cancel').onclick = () => document.title = 'cancel';
document.querySelector('#save').onclick = () => {
  const entries = Array.from(list.children, row => ({
    name:row.querySelector('[type=text]').value.trim(),format:row.querySelector('select').value,
    enabled:row.querySelector('[type=checkbox]').checked,code:row.querySelector('textarea').value.trim()
  }));
  document.title = 'cheats:' + JSON.stringify(catalog.concat(entries));
};
