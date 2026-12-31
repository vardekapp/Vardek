// In-canopy replacements for confirm()/prompt() plus a 10 s undo toast.
// Native browser dialogs block the page and can't be styled; every destructive
// action routes through these instead.
(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  const dlg = $("dlg");
  let onClose = null;

  function open(opts) {
    return new Promise((resolve) => {
      $("dlg-title").textContent = opts.title;
      $("dlg-body").textContent = opts.body || "";
      $("dlg-body").hidden = !opts.body;
      const input = $("dlg-input");
      input.hidden = opts.input === undefined;
      input.value = opts.input || "";
      $("dlg-warn").hidden = true;
      if (opts.validate) {
        input.oninput = () => opts.validate(input.value);
        opts.validate(input.value);
      } else {
        input.oninput = null;
      }
      const confirmBtn = $("dlg-confirm");
      confirmBtn.textContent = opts.confirmLabel || "Confirm";
      confirmBtn.className = opts.danger ? "btn-danger-solid" : "btn-primary";
      onClose = resolve;
      dlg.returnValue = "";
      dlg.showModal();
      if (!input.hidden) { input.focus(); input.select(); }
    });
  }
  $("dlg-cancel").addEventListener("click", () => dlg.close(""));
  $("dlg-confirm").addEventListener("click", () => dlg.close("ok"));
  $("dlg-input").addEventListener("keydown", (e) => {
    if (e.key === "Enter") { e.preventDefault(); dlg.close("ok"); }
  });
  dlg.addEventListener("close", () => {
    const cb = onClose;
    onClose = null;
    if (!cb) return;
    if (dlg.returnValue !== "ok") { cb(null); return; }
    const value = $("dlg-input").value.trim();
    cb($("dlg-input").hidden ? true : (value || null));
  });
  window.vardekConfirm = open;                       // resolves true | null
  window.vardekPrompt = open;                        // resolves string | null
  window.vardekDialogWarn = (text) => {
    $("dlg-warn").textContent = text || "";
    $("dlg-warn").hidden = !text;
  };

  // Transient "Saved ✓" on the live pill — the heartbeat confirms every write.
  let savedTimer = null;
  window.vardekSaved = (text) => {
    const state = $("ws-state"), label = $("ws-text");
    if (state.classList.contains("reconnecting")) return;   // never mask reconnect state
    if (savedTimer) clearTimeout(savedTimer);
    else state.dataset.prevText = label.textContent;
    label.textContent = text || "Saved ✓";
    savedTimer = setTimeout(() => {
      label.textContent = state.dataset.prevText || "Live · connected";
      savedTimer = null;
    }, 1200);
  };

  let undoTimer = null, undoAction = null;
  const dismissToast = () => { $("undo-toast").hidden = true; undoAction = null; };
  window.vardekUndoToast = (text, action) => {
    $("undo-text").textContent = text;
    undoAction = action;
    $("undo-toast").hidden = false;
    clearTimeout(undoTimer);
    undoTimer = setTimeout(dismissToast, 10000);
  };
  // Keep the toast alive while it holds keyboard focus; restart a short
  // grace timer when focus leaves.
  $("undo-toast").addEventListener("focusin", () => clearTimeout(undoTimer));
  $("undo-toast").addEventListener("focusout", () => {
    clearTimeout(undoTimer);
    if (undoAction) undoTimer = setTimeout(dismissToast, 4000);
  });
  $("undo-btn").addEventListener("click", () => {
    $("undo-toast").hidden = true;
    clearTimeout(undoTimer);
    const action = undoAction;
    undoAction = null;
    if (action) action();
  });
})();
