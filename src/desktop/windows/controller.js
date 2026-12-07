const controllerEditor = document.querySelector('#controller-editor');
const padGrid = document.querySelector('#controller-bindings');
const padName = document.querySelector('#controller-name');
const padStatus = document.querySelector('#capture-status');
const swapButton = document.querySelector('#controller-swap');
const clearButton = document.querySelector('#controller-clear');
const padDone = document.querySelector('#controller-done');
const padActions = ['A', 'B', 'Select', 'Start', 'Right', 'Left', 'Up', 'Down', 'R', 'L', 'Open library', 'Fast-forward', 'Quick save', 'Quick load', 'Turbo A', 'Turbo B', 'Cheat button'];
const profileLabels = ['Bottom face', 'Right face', 'Left face', 'Top face', 'L shoulder', 'R shoulder',
  'L trigger', 'R trigger', 'Options / −', 'Menu / +', 'Left stick click', 'Right stick click'];
const directionLabels = ['right', 'left', 'up', 'down'];
let padDraft, padScope, padSession = 0, latest = null, selected = -1, conflict = null, neutral = false;

function inputLabel(bit) {
  if (bit >= 24) return (bit < 28 ? 'D-pad ' : 'Stick ') + directionLabels[(bit - 24) % 4];
  return latest?.apple && bit < profileLabels.length ? profileLabels[bit] : 'Button ' + (bit + 1);
}
function drawPad() {
  [...padGrid.children].forEach((button, i) => {
    const labels = [];
    for (let bit = 0; bit < 32; bit++) {
      if (padDraft[i] & (1 << bit)) labels.push(inputLabel(bit));
    }
    button.lastChild.textContent = labels.join(' / ') || 'Unassigned';
    button.classList.toggle('held', Boolean(latest?.held & padDraft[i]));
    button.setAttribute('aria-pressed', String(i === selected));
  });
  clearButton.hidden = selected < 14 || !padDraft[selected];
  swapButton.hidden = !conflict;
  padDone.disabled = selected >= 0;
}
function stopCapture() {
  selected = -1;
  conflict = null;
  padStatus.textContent = 'Select a binding to change it. Press buttons to test the layout.';
  drawPad();
}
for (const [i, label] of padActions.entries()) {
  const button = document.createElement('button');
  const action = document.createElement('strong');
  action.textContent = label;
  button.append(action, document.createElement('small'));
  button.onclick = () => {
    selected = i;
    conflict = null;
    neutral = false;
    padStatus.textContent = 'Release the controls, then press one input for ' + label + '. Escape cancels.';
    drawPad();
  };
  padGrid.append(button);
}
controllerButton.onclick = () => {
  padScope = scope.value;
  padDraft = (controllers[padScope] ?? controllers.defaults).slice();
  latest = null;
  padName.textContent = 'Checking for a controller…';
  stopCapture();
  controllerEditor.showModal();
  document.title = 'live:' + ++padSession;
};
function updateController(sample) {
  if (!controllerEditor.open || sample.session !== padSession) return;
  const previous = latest;
  latest = sample;
  padName.textContent = sample.name ?? 'Connect a controller to test or change a binding.';
  if (selected >= 0 && (!sample.name || !sample.focused || (previous && previous.name !== sample.name))) {
    stopCapture();
    return;
  }
  if (selected >= 0 && !conflict) {
    if (sample.held === 0) neutral = true;
    else if (neutral) {
      neutral = false;
      const bit = sample.held;
      if ((bit & (bit - 1)) !== 0) {
        padStatus.textContent = 'Release the controls and press one button or direction.';
      } else {
        const owner = padDraft.findIndex(mask => (mask & bit) !== 0);
        if (owner >= 0 && owner < 11 && owner !== selected && padDraft[owner] === bit && !padDraft[selected]) {
          padStatus.textContent = 'That input is the only binding for ' + padActions[owner] + '. Choose another input or rebind that action first.';
        } else if (owner >= 0 && owner !== selected) {
          conflict = {owner, bit};
          const swap = padDraft[owner] === bit;
          swapButton.textContent = swap ? 'Swap bindings' : 'Move input';
          padStatus.textContent = inputLabel(31 - Math.clz32(bit)) + ' is already bound to ' + padActions[owner] + '.';
        } else {
          padDraft[selected] = bit;
          stopCapture();
          return;
        }
      }
    }
  }
  drawPad();
}
clearButton.onclick = () => {
  padDraft[selected] = 0;
  stopCapture();
};
swapButton.onclick = () => {
  if (!conflict) return;
  const {owner, bit} = conflict;
  padDraft[owner] = padDraft[owner] === bit ? padDraft[selected] : (padDraft[owner] & ~bit) >>> 0;
  padDraft[selected] = bit;
  stopCapture();
};
document.querySelector('#controller-restore').onclick = () => {
  padDraft = factory_controller.slice();
  stopCapture();
};
controllerEditor.oncancel = event => {
  if (selected >= 0) {
    event.preventDefault();
    stopCapture();
  }
};
controllerEditor.onclose = () => {
  if (document.title.startsWith('live:')) document.title = 'Settings';
};
document.querySelector('#controller-cancel').onclick = () => controllerEditor.close();
padDone.onclick = () => {
  if (controllers[padScope] !== null || padDraft.some((mask, i) => mask !== controllers.defaults[i])) {
    controllers[padScope] = padDraft;
  }
  controllerEditor.close();
  render();
};
