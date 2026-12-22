// Only the loopback preview server injects this script.
(() => {
  const versions = JSON.parse(document.currentScript.dataset.versions);
  const style = document.createElement("style");
  style.textContent = `
    #copy-tools { position: fixed; z-index: 10; right: 1rem; bottom: 1rem; display: flex;
      align-items: center; gap: .6rem; background: var(--surface); color: var(--text);
      border: 1px solid var(--border); padding: .3rem; border-radius: .6rem; font-size: .84rem;
      max-width: calc(100vw - 2rem); box-shadow: 0 2px 12px #0002 }
    #copy-tools button { white-space: nowrap }
    #copy-tools output:not(:empty) { padding-left: .4rem }
    #copy-tools output:empty { display: none }
    body.copy-edit { padding-bottom: 5rem }
    .copy-edit [data-copy] { cursor: text; border-radius: 2px; white-space: pre-wrap }
    .copy-edit [data-copy]:hover, .copy-edit [data-copy]:focus { outline: 1px dashed var(--accent); outline-offset: 2px }
    .copy-edit [data-copy]:focus { outline-style: solid }
    .copy-edit [data-failed] { outline: 2px solid #da6353 }
  `;
  document.head.append(style);
  const tools = document.createElement("div");
  tools.id = "copy-tools";
  tools.innerHTML = '<output aria-live="polite"></output><button type="button">Edit copy</button>';
  document.body.append(tools);
  const status = tools.querySelector("output");
  const toggle = tools.querySelector("button");
  const fields = [...document.querySelectorAll("[data-copy]")];
  const saved = new Map(fields.map(field => [field.dataset.copy, field.textContent]));
  let editing = false;
  let pending = 0;
  let queue = Promise.resolve();

  function mode(on) {
    editing = on;
    document.body.classList.toggle("copy-edit", on);
    toggle.textContent = on ? "Done" : "Edit copy";
    status.textContent = on ? "Enter to save · Esc to cancel" : "";
    for (const field of fields) {
      if (on) field.contentEditable = "plaintext-only";
      else field.removeAttribute("contenteditable");
    }
  }
  toggle.onclick = async () => {
    if (editing) {
      document.activeElement.closest("[data-copy]")?.blur();
      await queue;
    }
    if (document.querySelector("[data-failed]")) return;
    mode(!editing);
  };

  function commit(field) {
    const key = field.dataset.copy;
    const file = key.split(":")[0];
    const text = field.innerText.trim();
    if (!text || text === saved.get(key)) {
      field.textContent = saved.get(key);
      delete field.dataset.failed;
      if (!pending) status.textContent = "";
      return;
    }
    pending++;
    status.textContent = "Saving…";
    queue = queue.then(async () => {
      const response = await fetch("/_copy", {
        method: "POST", headers: {"Content-Type":"application/json"},
        body: JSON.stringify({ key, text, revision: versions[file] }),
      });
      if (!response.ok) throw new Error(await response.text());
      versions[file] = await response.text();
      saved.set(key, text);
      for (const other of fields) {
        if (other.dataset.copy === key && other !== document.activeElement) other.textContent = text;
      }
      if (key.startsWith("guide.json:")) document.title = document.querySelector("article h1").textContent + " · Zaza guide";
      delete field.dataset.failed;
      status.textContent = "Saved";
    }).catch(error => {
      field.dataset.failed = "";
      status.textContent = error.message;
    }).finally(() => pending--);
  }

  for (const field of fields) {
    field.addEventListener("blur", () => {
      if (editing) commit(field);
    });
    field.addEventListener("keydown", event => {
      event.stopPropagation();
      if (event.isComposing) return;
      const save = (event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "s";
      if (event.key === "Escape") field.textContent = saved.get(field.dataset.copy);
      else if (!save && (event.key !== "Enter" || event.shiftKey)) return;
      event.preventDefault();
      field.blur();
    });
  }

  // Keep links, form controls and the player usable outside the text being edited.
  document.addEventListener("click", event => {
    if (editing && event.target.closest("[data-copy]")) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
  }, true);
  window.addEventListener("beforeunload", event => {
    if (pending || document.querySelector("[data-failed]")) {
      event.preventDefault();
      event.returnValue = "";
    }
  });
})();
