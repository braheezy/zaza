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
const controllerEditor = document.querySelector('#controller-editor');
const padGrid = document.querySelector('#controller-bindings');
const padConsole = padGrid.querySelector('.console');
const padExtras = padGrid.querySelector('.extras');
const speedrunBindings = padGrid.querySelector('.speedrun-bindings');
const padScreen = padConsole.querySelector('.screen');
const padButtons = [];
const padStatus = document.querySelector('#capture-status');
const swapButton = document.querySelector('#controller-swap');
const clearButton = document.querySelector('#controller-clear');
const padDone = document.querySelector('#controller-done');
const speedrunActions = ['Start / Split', 'Reset timer', 'Undo split', 'Skip split', 'Pause / Resume timer', 'Show timer', 'Reset and retry'];
const padActions = ['A', 'B', 'Select', 'Start', 'Right', 'Left', 'Up', 'Down', 'R', 'L', 'Open library', 'Fast-forward', 'Quick save', 'Quick load', 'Turbo A', 'Turbo B', 'Cheat button', ...speedrunActions];
const profileLabels = ['Bottom face', 'Right face', 'Left face', 'Top face', 'L shoulder', 'R shoulder',
  'L trigger', 'R trigger', 'Options / −', 'Menu / +', 'Left stick click', 'Right stick click'];
const directionLabels = ['right', 'left', 'up', 'down'];
const deviceButtons = [...document.querySelectorAll('#devices button')];
const layoutMode = document.querySelector('#layout-mode');
const configureInput = document.querySelector('#configure-input');
let keyboardMode, drafts, custom;
let padDraft, padScope, padSession = 0, latest = null, selected = -1, conflict = null, neutral = false;

function inputLabel(bit) {
  if (bit >= 24) return (bit < 28 ? 'D-pad ' : 'Stick ') + directionLabels[(bit - 24) % 4];
  return latest?.apple && bit < profileLabels.length ? profileLabels[bit] : 'Button ' + (bit + 1);
}
function drawPad() {
  let detail = '';
  padButtons.forEach((button, i) => {
    const labels = [];
    if (keyboardMode) labels.push(label(padDraft[i]));
    else {
      for (let bit = 0; bit < 32; bit++) {
        if (padDraft[i] & (1 << bit)) labels.push(inputLabel(bit));
      }
    }
    const binding = labels.join(' / ') || 'Unassigned';
    const bit = 31 - Math.clz32(padDraft[i] & -padDraft[i]);
    // Keep long profile labels and compound bindings on the handheld screen.
    const shortLabel = bit >= 24 ? ['→','←','↑','↓'][bit % 4] : 'B' + (bit + 1);
    button.lastChild.textContent = keyboardMode || i >= 10 ? binding : shortLabel;
    button.setAttribute('aria-label', button.dataset.action + ', ' + binding);
    button.dataset.binding = binding;
    if (button === document.activeElement || button.matches(':hover') || latest?.held & padDraft[i])
      detail = button.dataset.action + ' · ' + binding;
    button.classList.toggle('held', Boolean(latest?.held & padDraft[i]));
    button.setAttribute('aria-pressed', String(i === selected));
  });
  padScreen.textContent = selected >= 0 ? padButtons[selected].dataset.action : detail || latest?.name || '';
  clearButton.hidden = selected < (keyboardMode ? 10 : 11) || !padDraft[selected] || padDraft[selected] === 'none';
  swapButton.hidden = !conflict;
  padDone.disabled = selected >= 0;
}
const bindingHints = {
  'Turbo A': 'Hold to press A repeatedly.',
  'Turbo B': 'Hold to press B repeatedly.',
  'Quick save': 'Hold for half a second to save. Hold with Fast-forward to rewind.',
  'Fast-forward': 'Hold with Quick save to browse rewind checkpoints.',
  'Start / Split': 'Start timing or complete the next split while playing.',
  'Reset timer': 'End the current attempt and record its history.',
  'Undo split': 'Return to the preceding split.',
  'Skip split': 'Advance past the current split.',
  'Pause / Resume timer': 'Pause or resume the real-time timer.',
  'Show timer': 'Open the speedrun timer window.',
  'Reset and retry': 'Record the current attempt, reset the timer, and restart the cartridge.',
};
function showBindingHint(button) {
  if (selected >= 0) return;
  if (!keyboardMode && !latest?.name) {
    padStatus.textContent = latest ? 'Connect a controller to test or change a binding.' : 'Checking for a controller…';
    return;
  }
  padStatus.textContent = bindingHints[button?.dataset?.action] ??
    (keyboardMode ? 'Select a button, then press its new key.' : 'Select a binding to change it. Press buttons to test the layout.');
}
function stopCapture() {
  selected = -1;
  conflict = null;
  showBindingHint(document.activeElement);
  drawPad();
}
function showDevice(keyboard) {
  keyboardMode = keyboard;
  deviceButtons.forEach((button, i) => button.setAttribute('aria-pressed', String(i === (keyboard ? 0 : 1))));
  padDraft = keyboard ? drafts.keys : drafts.pad;
  layoutMode.hidden = padScope === 'defaults';
  layoutMode.value = custom[Number(keyboard)] ? 'custom' : '';
  latest = null;
  padButtons.length = 0;
  padConsole.replaceChildren(padScreen);
  padExtras.replaceChildren();
  speedrunBindings.replaceChildren();
  const actions = keyboard ? padActions.slice(0, 10).concat(padActions.slice(14)) : padActions;
    for (const [i, label] of actions.entries()) {
    const button = document.createElement('button');
    const action = document.createElement('small');
    action.textContent = label.toUpperCase();
    button.className = 'binding' + (i < 10 ? ' ' + label.toLowerCase() : '');
    button.dataset.action = label;
    button.append(action, document.createTextNode(''));
    button.onfocus = () => {
      showBindingHint(button);
      if (selected < 0) padScreen.textContent = label + ' · ' + button.dataset.binding;
    };
    button.onblur = () => showBindingHint(null);
    button.onclick = () => {
      if (!keyboardMode && !latest?.name) return;
      selected = i;
      conflict = null;
      neutral = false;
      padStatus.textContent = keyboardMode ? 'Press a key for ' + label + '. Escape cancels.' : 'Release the controls, then press one input for ' + label + '. Escape cancels.';
      drawPad();
    };
    padButtons.push(button);
    (i < 10 ? padConsole : i >= actions.length - speedrunActions.length ? speedrunBindings : padExtras).append(button);
  }
  bindingPager(padExtras, stopCapture);
  stopCapture();
  document.title = keyboard ? 'Settings' : 'live:' + ++padSession;
}
deviceButtons.forEach((button, i) => button.onclick = () => {
  if (keyboardMode !== (i === 0)) showDevice(i === 0);
});
configureInput.onclick = () => {
  padScope = scope.value;
  drafts = {
    keys: (layouts[padScope] ?? layouts.defaults).split(','),
    pad: (controllers[padScope] ?? controllers.defaults).slice(),
  };
  custom = [controllers[padScope] !== null, layouts[padScope] !== null];
  showDevice(true);
  controllerEditor.showModal();
};
layoutMode.onchange = () => {
  custom[Number(keyboardMode)] = layoutMode.value === 'custom';
  if (!layoutMode.value) {
    if (keyboardMode) drafts.keys = layouts.defaults.split(',');
    else drafts.pad = controllers.defaults.slice();
  }
  showDevice(keyboardMode);
};
function changedBinding() {
  custom[Number(keyboardMode)] = true;
  layoutMode.value = 'custom';
  stopCapture();
}
controllerEditor.addEventListener('keydown', event => {
  if (!keyboardMode || selected < 0 || conflict || event.isComposing) return;
  if (event.code === 'Escape') return;
  if (event.code === 'Tab') { stopCapture(); return; }
  event.preventDefault();
  if (event.repeat) return;
  if (!event.metaKey && !event.ctrlKey && !event.altKey && selected >= 10 &&
      (event.code === 'Delete' || event.code === 'Backspace')) {
    clearButton.click();
    return;
  }
  const key = physical(event.code);
  if (!key || reserved.has(key) || event.metaKey || event.ctrlKey || event.altKey) {
    padStatus.textContent = 'Choose another key. This key or shortcut is unavailable.';
    return;
  }
  const owner = padDraft.indexOf(key);
  if (owner === selected) return stopCapture();
  if (owner < 0) {
    padDraft[selected] = key;
    return changedBinding();
  }
  if (owner < 10 && padDraft[selected] === 'none') {
    padStatus.textContent = label(key) + ' is required for ' + padButtons[owner].dataset.action + '. Choose another key.';
    return;
  }
  conflict = {owner};
  swapButton.textContent = 'Swap keys';
  padStatus.textContent = label(key) + ' controls ' + padButtons[owner].dataset.action + '.';
  drawPad();
  swapButton.focus();
});
function updateController(sample) {
  if (keyboardMode || !controllerEditor.open || sample.session !== padSession) return;
  const previous = latest;
  latest = sample;
  if (previous?.name !== sample.name || !previous) showBindingHint(document.activeElement);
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
          changedBinding();
          return;
        }
      }
    }
  }
  drawPad();
}
clearButton.onclick = () => {
  padDraft[selected] = keyboardMode ? 'none' : 0;
  changedBinding();
};
swapButton.onclick = () => {
  if (!conflict) return;
  const {owner, bit} = conflict;
  if (keyboardMode) {
    [padDraft[owner], padDraft[selected]] = [padDraft[selected], padDraft[owner]];
    return changedBinding();
  }
  padDraft[owner] = padDraft[owner] === bit ? padDraft[selected] : (padDraft[owner] & ~bit) >>> 0;
  padDraft[selected] = bit;
  changedBinding();
};
document.querySelector('#controller-restore').onclick = () => {
  padDraft.splice(0, padDraft.length, ...(keyboardMode ? factoryKeys : factory_controller));
  changedBinding();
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
  controllers[padScope] = custom[0] ? drafts.pad : null;
  layouts[padScope] = custom[1] ? drafts.keys.join(',') : null;
  controllerEditor.close();
  render();
};
if (input_pane) {
  document.querySelector('[name=pane][value=input]').click();
  configureInput.click();
}
