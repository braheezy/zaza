if (window.Prism) {
  // The shell examples start with a command, often a local executable.
  if (Prism.languages.bash) {
    Prism.languages.insertBefore("bash", "function", {
      executable: { pattern: /^[\w./-]+(?=\s)/m, alias: "function" },
    });
  }
  for (const code of document.querySelectorAll('code[class^="language-"]')) {
    // Keep the local copy editor's editable span and its event handlers.
    Prism.highlightElement(code.querySelector("[data-copy]") || code);
  }
}
