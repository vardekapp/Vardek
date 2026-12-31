(function () {
  "use strict";
  let config = null;
  let library = [];       // /api/widgets .widgets
  let scanErrors = [];    // /api/widgets .errors

  const el = (id) => document.getElementById(id);
  const showError = (text) => {
    el("w-error").textContent = text || "";
    el("w-error").hidden = !text;
  };

  const RELAY = { "X-Vardek-Relay": "1", "X-Vardek-Admin": "1" };

  // Status belongs to the current installation; values never leave the daemon.
  const secretStatusCache = new Map();
  function statusKey(w) { return w.id + ":" + w.installationID; }
  function fetchSecretStatus(w) {
    const cacheKey = statusKey(w);
    let p = secretStatusCache.get(cacheKey);
    if (!p) {
      p = fetch("/api/secrets/" + encodeURIComponent(w.id), {
        headers: { ...RELAY, "X-Vardek-Admin": "1",
          "X-Vardek-Installation": w.installationID },
      }).then(async (r) => {
        const body = await r.json();
        if (!r.ok) throw new Error(body.error || "HTTP " + r.status);
        return body;
      });
      secretStatusCache.set(cacheKey, p);
      p.catch(() => secretStatusCache.delete(cacheKey));
    }
    return p;
  }
  async function widgetRequest(url, options) {
    const r = await fetch(url, options);
    if (r.status === 204) return;
    const body = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(body.error || "HTTP " + r.status);
    return body;
  }

  function put(next) {
    return window.vardekConfig.save(next, RELAY).then((res) => {
      if (res.ok) { showError(null); vardekSaved(); return true; }
      showError(res.error);
      return false;
    });
  }

  function widget(id) { return library.find((w) => w.id === id); }

  // Raw sensor names for gauge "sensor" fields — fetched once, shared.
  let sensorNamesPromise = null;
  function sensorNames() {
    if (!sensorNamesPromise) {
      sensorNamesPromise = fetch("/api/sensors", { headers: RELAY }).then((r) => r.json())
        .then((body) => body.sensors || []).catch(() => []);
    }
    return sensorNamesPromise;
  }
  // Plain-language hint for a raw Apple Silicon HID sensor name. These names
  // come straight from the HID layer (M-series specific, unlabeled by Apple),
  // so the mapping is best-effort by naming convention.
  function sensorHint(name) {
    if (/tcal/i.test(name)) return "calibration reference — not a real temp, skip";
    if (/NAND/i.test(name)) return "SSD flash temperature";
    if (/tdie/i.test(name)) return "on-die SoC temp — CPU/GPU heat (good default)";
    if (/tdev/i.test(name)) return "package/board temp — steadier, ambient-ish";
    return null;
  }
  function sensorOptionLabel(name) {
    const hint = sensorHint(name);
    return hint ? name + " — " + hint : name;
  }
  // A real dropdown for the sensor field: fills from /api/sensors, keeps the
  // current value even if the sensor is momentarily absent from the list.
  function sensorSelect(current) {
    const select = document.createElement("select");
    const placeholder = document.createElement("option");
    placeholder.value = ""; placeholder.textContent = "— pick a sensor —";
    select.appendChild(placeholder);
    if (current) {
      const keep = document.createElement("option");
      keep.value = current; keep.textContent = sensorOptionLabel(current); keep.selected = true;
      select.appendChild(keep);
    }
    sensorNames().then((names) => {
      names.forEach((name) => {
        if (name === current) return;  // already present
        const option = document.createElement("option");
        option.value = name; option.textContent = sensorOptionLabel(name);
        select.appendChild(option);
      });
    });
    return select;
  }

  // Grid-fit prediction (client-side only — ConfigStore is the real enforcer,
  // ADR-0001) and the hero-map session reducer both live in session-reducer.js.
  // These three are thin delegates so the handful of non-session call sites
  // (sizeChips, startPlace) don't need to know about `config` vs `ctx`.
  function occupiedCells(except, page) {
    return SessionReducer.occupiedCells(config.widgets, except, page);
  }

  function fits(col, row, size, taken) {
    return SessionReducer.fits(col, row, size, config.grid, taken);
  }

  function firstFreeSlot(size) {
    return SessionReducer.firstFreeSlot(config.widgets, config.grid, size);
  }

  function instanceDefaults(w) {
    const defaults = {};
    Object.keys(w.settingsSchema || {}).forEach((key) => {
      const f = w.settingsSchema[key];
      if (f.type === "secret") return;  // ponytail: secrets live in Keychain, never in config.json
      if (f.default !== undefined) defaults[key] = f.default;
    });
    return defaults;
  }

  function addInstance(w) {
    const placement = firstFreeSlot(w.sizes[0]);
    if (!placement) { showError("No free slot for " + w.name); return; }
    const base = w.id.split(".").pop();
    let n = 1;
    while (config.widgets.some((x) => x.instanceId === base + "-" + n)) n++;
    const next = structuredClone(config);
    next.widgets.push({
      widgetId: w.id, instanceId: base + "-" + n, enabled: true,
      settings: instanceDefaults(w), page: placement.page, slot: placement.slot,
    });
    put(next);
  }

  function removeAll(w) {
    const insts = config.widgets.filter((x) => x.widgetId === w.id);
    if (!insts.length) return;
    const what = insts.length === 1
      ? insts[0].instanceId + " and its settings"
      : "all " + insts.length + " placements of " + w.name + " and their settings";
    vardekConfirm({
      title: "Remove " + w.name + "?",
      body: "Removes " + what + " from the carousel.",
      confirmLabel: "Remove", danger: true,
    }).then((ok) => {
      if (!ok) { renderCards(); return; }   // re-sync the detail toggle
      const removed = config.widgets.filter((x) => x.widgetId === w.id);
      const next = structuredClone(config);
      next.widgets = next.widgets.filter((x) => x.widgetId !== w.id);
      put(next).then((done) => {
        if (done) vardekUndoToast("Removed " + w.name,
          () => put(ConfigEdits.restoreInstances(config, removed)));
      });
    });
  }

  // ---- settings forms -------------------------------------------------------

  // Secret fields are a structurally different beast from every other field
  // type: they don't go through config.json (put()) at all — a value here
  // would defeat "secrets never touch config.json" (see instanceDefaults'
  // ponytail comment) — instead they PUT/DELETE directly to /api/secrets,
  // write-only (GET returns set-status only, never the value). Named and
  // called from its own dispatch branch below instead of a mid-loop `continue`, so this divergence is visible at
  // the call site, not buried in settingsForm's generic loop.
  function secretField(container, fieldId, label, inst, key) {
    const installation = widget(inst.widgetId);
    const status = document.createElement("span");
    status.style.cssText = "font-size:11px;color:var(--text-dim);margin-left:6px";
    status.setAttribute("aria-live", "polite");
    const refreshStatus = () => {
      fetchSecretStatus(installation)
        .then((body) => {
          const entry = (body.keys || []).find((k) => k.key === key);
          status.textContent = !body.approved ? "approval required" :
            (entry && entry.set ? "set" : "not set");
        })
        .catch((err) => { status.textContent = "status unavailable"; showError(err.message); });
    };
    const invalidateAndRefresh = () => {
      secretStatusCache.delete(statusKey(installation));
      refreshStatus();
    };
    const input = document.createElement("input");
    input.type = "password";
    input.autocomplete = "off";
    input.spellcheck = false;
    input.id = fieldId;
    input.placeholder = installation.approved ? "enter new value…" : "Approve installation first";
    input.disabled = !installation.approved;
    input.addEventListener("change", () => {
      if (!input.value) return;
      fetch("/api/secrets/" + encodeURIComponent(inst.widgetId) + "/" + encodeURIComponent(key), {
        method: "PUT",
        headers: { ...RELAY, "Content-Type": "application/json" },
        body: JSON.stringify({ value: input.value,
          installationID: installation.installationID }),
      }).then((r) => {
        if (r.status === 204) { showError(null); vardekSaved(); input.value = ""; invalidateAndRefresh(); }
        else return r.json().catch(() => ({})).then((b) => showError(b.error || "HTTP " + r.status));
      }).catch((err) => showError(err.message || String(err)));
    });
    const clearBtn = document.createElement("button");
    clearBtn.textContent = "Clear";
    clearBtn.disabled = !installation.approved;
    clearBtn.style.cssText = "margin-left:6px";
    clearBtn.addEventListener("click", () => {
      fetch("/api/secrets/" + encodeURIComponent(inst.widgetId) + "/" + encodeURIComponent(key), { method: "DELETE", headers: { ...RELAY, "X-Vardek-Installation": installation.installationID } })
        .then((r) => {
          if (r.status === 204) { showError(null); vardekSaved("Cleared ✓"); invalidateAndRefresh(); }
          else return r.json().catch(() => ({})).then((b) => showError(b.error || "HTTP " + r.status));
        }).catch((err) => showError(err.message || String(err)));
    });
    label.appendChild(status);
    container.appendChild(label);
    container.appendChild(input);
    container.appendChild(clearBtn);
    refreshStatus();
  }

  // The one non-secret field with bespoke UI (a live dropdown + hint text
  // instead of a bare input) — still a normal config-field save (put()), just
  // not through the generic input/checkbox/select branch below.
  function sensorField(container, fieldId, label, inst, key, current) {
    const input = sensorSelect(current == null ? "" : String(current));
    input.id = fieldId;
    const hint = document.createElement("div");
    hint.className = "sub";
    hint.style.cssText = "margin:2px 0 4px";
    hint.textContent = "tdie = SoC die temp (CPU/GPU heat, best default) · " +
      "tdev = board temp · NAND = SSD · tcal = skip. PMU/PMU2 are the two power dies.";
    container.appendChild(label);
    container.appendChild(input);
    container.appendChild(hint);
    input.addEventListener("change", () => {
      const next = structuredClone(config);
      const target = next.widgets.find((w) => w.instanceId === inst.instanceId);
      if (!target) return;
      target.settings = target.settings || {};
      target.settings[key] = input.value;
      put(next);
    });
  }

  // Macro Pad button picker: a checklist over the global config.actions
  // catalog (shared across every Macro Pad instance/page — the widget itself
  // only ever gets {id,label,icon}, command text never crosses into the
  // widget document, see docs/ARCHITECTURE.md). Selection is still stored as the
  // widget's plain comma-separated id string; only the editing UI changes.
  const ACTION_TYPES = [
    { value: "open", label: "Open an app or website",
      cmdLabel: "App path or URL", cmdPlaceholder: "/Applications/Calculator.app or https://example.com" },
    { value: "shell", label: "Run a command",
      cmdLabel: "Shell command", cmdPlaceholder: "say hello" },
    { value: "applescript", label: "Run an AppleScript",
      cmdLabel: "AppleScript", cmdPlaceholder: 'tell application "Music" to playpause' },
    { value: "profile", label: "Switch to a profile",
      cmdLabel: "Profile name", cmdPlaceholder: "Evening" },
  ];

  function actionsPickerField(container, fieldId, label, inst, key, current) {
    label.textContent = "Buttons";
    container.appendChild(label);

    const list = document.createElement("div");
    list.className = "act-list";
    list.id = fieldId;
    container.appendChild(list);

    const addMore = document.createElement("button");
    addMore.type = "button";
    addMore.className = "w-addmore";
    addMore.textContent = "+ New button…";
    container.appendChild(addMore);

    let editorEl = null;
    function closeEditor() { if (editorEl) { editorEl.remove(); editorEl = null; } }

    function selectedIds() {
      return String(current || "").split(",").map((s) => s.trim()).filter(Boolean);
    }

    // Persist a new selection list for this instance.
    function saveSelection(ids) {
      const next = structuredClone(config);
      const target = next.widgets.find((w) => w.instanceId === inst.instanceId);
      if (!target) return;
      target.settings = target.settings || {};
      target.settings[key] = ids.join(",");
      put(next);
    }

    // Create or update an action in the global catalog. Pass `andSelect: true`
    // when creating, to also add it to this instance's button list in the
    // same save (one PUT, no dangling unselected new button).
    function saveAction(existingId, data, andSelect) {
      const next = structuredClone(config);
      next.actions = next.actions || [];
      if (existingId) {
        const idx = next.actions.findIndex((a) => a.id === existingId);
        if (idx >= 0) next.actions[idx] = Object.assign({ id: existingId }, data);
      } else {
        let n = next.actions.length + 1;
        while (next.actions.some((a) => a.id === "action-" + n)) n++;
        const id = "action-" + n;
        next.actions.push(Object.assign({ id }, data));
        if (andSelect) {
          const target = next.widgets.find((w) => w.instanceId === inst.instanceId);
          if (target) {
            target.settings = target.settings || {};
            const ids = selectedIds();
            // An empty list already means "show every button" — leave it empty
            // so the new one is included automatically, instead of narrowing
            // the pad down to just this one new button.
            if (ids.length > 0) {
              ids.push(id);
              target.settings[key] = ids.join(",");
            }
          }
        }
      }
      put(next);
    }

    function removeFromCatalog(id, label) {
      vardekConfirm({
        title: "Remove button “" + (label || id) + "”?",
        body: "Removes this button from every Macro Pad that uses it.",
        confirmLabel: "Remove", danger: true,
      }).then((ok) => {
        if (!ok) return;
        const next = structuredClone(config);
        next.actions = (next.actions || []).filter((a) => a.id !== id);
        const target = next.widgets.find((w) => w.instanceId === inst.instanceId);
        if (target && target.settings && target.settings[key]) {
          target.settings[key] = selectedIds().filter((i) => i !== id).join(",");
        }
        put(next);
      });
    }

    function openEditor(existing) {
      closeEditor();
      editorEl = document.createElement("div");
      editorEl.className = "act-editor";

      const labelField = document.createElement("label");
      labelField.textContent = "Button label";
      const labelInput = document.createElement("input");
      labelInput.type = "text";
      labelInput.value = existing ? existing.label || "" : "";
      labelInput.placeholder = "e.g. Play/Pause";

      const iconField = document.createElement("label");
      iconField.textContent = "Icon (emoji, optional)";
      const iconInput = document.createElement("input");
      iconInput.type = "text";
      iconInput.value = existing ? existing.icon || "" : "";
      iconInput.placeholder = "🎵";

      const typeField = document.createElement("label");
      typeField.textContent = "What does this button do?";
      const typeSelect = document.createElement("select");
      ACTION_TYPES.forEach((t) => {
        const o = document.createElement("option");
        o.value = t.value; o.textContent = t.label;
        o.selected = existing ? existing.type === t.value : t.value === "open";
        typeSelect.appendChild(o);
      });

      const cmdField = document.createElement("label");
      const cmdInput = document.createElement("input");
      cmdInput.type = "text";
      cmdInput.value = existing ? existing.command || "" : "";
      function syncCmdField() {
        const t = ACTION_TYPES.find((t) => t.value === typeSelect.value) || ACTION_TYPES[0];
        cmdField.textContent = t.cmdLabel;
        cmdInput.placeholder = t.cmdPlaceholder;
      }
      syncCmdField();
      typeSelect.addEventListener("change", syncCmdField);

      const row = document.createElement("div");
      row.className = "act-editor-row";
      const cancel = document.createElement("button");
      cancel.type = "button";
      cancel.textContent = "Cancel";
      cancel.addEventListener("click", closeEditor);
      const save = document.createElement("button");
      save.type = "button";
      save.className = "btn-primary";
      save.textContent = "Save";
      save.addEventListener("click", () => {
        const data = {
          label: labelInput.value.trim() || "Untitled",
          type: typeSelect.value,
          command: cmdInput.value.trim(),
        };
        if (iconInput.value.trim()) data.icon = iconInput.value.trim();
        saveAction(existing ? existing.id : null, data, !existing);
        closeEditor();
      });
      row.append(cancel, save);

      editorEl.append(labelField, labelInput, iconField, iconInput,
                       typeField, typeSelect, cmdField, cmdInput, row);
      container.insertBefore(editorEl, addMore);
      labelInput.focus();
    }

    function renderList() {
      list.innerHTML = "";
      const ids = selectedIds();
      const catalog = config.actions || [];
      // Empty selection means "show every button" at runtime (the widget's own
      // default), not "show nothing" — reflect that as all-checked here so the
      // picker matches what's actually on the panel; the first toggle switches
      // it to an explicit set, same as it always has.
      const impliedAll = ids.length === 0;
      catalog.forEach((action) => {
        const chip = document.createElement("div");
        chip.className = "act-chip";
        const cb = document.createElement("input");
        cb.type = "checkbox";
        cb.checked = impliedAll || ids.includes(action.id);
        cb.setAttribute("aria-label", "Show “" + (action.label || action.id) + "” on this pad");
        cb.addEventListener("change", () => {
          const base = impliedAll ? catalog.map((a) => a.id) : ids;
          const next = new Set(base);
          cb.checked ? next.add(action.id) : next.delete(action.id);
          saveSelection(Array.from(next));
        });
        const icon = document.createElement("span");
        icon.className = "act-icon";
        icon.textContent = action.icon || "•";
        const nameBtn = document.createElement("button");
        nameBtn.type = "button";
        nameBtn.className = "act-label";
        nameBtn.textContent = action.label || action.id;
        nameBtn.title = "Edit this button";
        nameBtn.addEventListener("click", () => openEditor(action));
        const remove = document.createElement("button");
        remove.type = "button";
        remove.className = "act-remove";
        remove.textContent = "✕";
        remove.title = "Remove from catalog";
        remove.addEventListener("click", () => removeFromCatalog(action.id, action.label));
        chip.append(cb, icon, nameBtn, remove);
        list.appendChild(chip);
      });
      // Ids this instance references that no longer exist in the catalog —
      // flag rather than silently drop, mirroring the widget's own runtime
      // "missing" state so nothing disappears without the admin noticing.
      ids.filter((id) => !catalog.some((a) => a.id === id)).forEach((id) => {
        const chip = document.createElement("div");
        chip.className = "act-chip missing";
        const cb = document.createElement("input");
        cb.type = "checkbox";
        cb.checked = true;
        cb.setAttribute("aria-label", "Remove missing button “" + id + "”");
        cb.addEventListener("change", () => saveSelection(ids.filter((i) => i !== id)));
        const icon = document.createElement("span");
        icon.className = "act-icon";
        icon.textContent = "⚠️";
        const nameBtn = document.createElement("span");
        nameBtn.className = "act-label";
        nameBtn.textContent = id + " (removed from catalog)";
        chip.append(cb, icon, nameBtn);
        list.appendChild(chip);
      });
      if (!catalog.length) {
        const empty = document.createElement("div");
        empty.className = "sub";
        empty.textContent = "No buttons yet — add one below.";
        list.appendChild(empty);
      }
    }

    addMore.addEventListener("click", () => openEditor(null));
    renderList();
  }

  // boolean / enum / text / number / color — every field type that's a plain
  // config value saved through put().
  function genericField(container, fieldId, label, inst, key, field, current) {
    let input;
    if (field.type === "boolean") {
      input = document.createElement("input");
      input.type = "checkbox";
      input.checked = !!current;
      input.id = fieldId;
      label.htmlFor = fieldId;
      input.addEventListener("change", () => {
        const next = structuredClone(config);
        const target = next.widgets.find((w) => w.instanceId === inst.instanceId);
        if (!target) return;
        target.settings = target.settings || {};
        target.settings[key] = input.checked;
        put(next);
      });
      const row = document.createElement("div");
      row.className = "bool-row";
      row.append(input, label);
      container.appendChild(row);
      return;
    } else if (field.type === "enum") {
      input = document.createElement("select");
      (field.values || []).forEach((v) => {
        const option = document.createElement("option");
        option.value = v; option.textContent = v; option.selected = v === current;
        input.appendChild(option);
      });
    } else {
      input = document.createElement("input");
      input.type = field.type === "number" ? "number" : field.type === "color" ? "color" : "text";
      input.value = current == null ? "" : current;
    }
    input.id = fieldId;
    input.addEventListener("change", () => {
      if (field.type === "number" && input.value === "") return;  // skip: empty clears without intent
      const next = structuredClone(config);
      const target = next.widgets.find((w) => w.instanceId === inst.instanceId);
      if (!target) return;
      target.settings = target.settings || {};
      target.settings[key] =
        field.type === "number" ? Number(input.value) : input.value;
      put(next);
    });
    container.appendChild(label);
    container.appendChild(input);
  }

  function settingsForm(inst, schema) {
    const container = document.createElement("div");
    container.className = "settings";
    let boolGrid = null; // consecutive boolean fields share one 2-up grid
    for (const key of Object.keys(schema)) {
      const field = schema[key];
      const fieldId = "f-" + inst.instanceId + "-" + key;
      const label = document.createElement("label");
      label.textContent = field.label || key;
      label.htmlFor = fieldId;
      const current = inst.settings && key in inst.settings ? inst.settings[key] : field.default;
      if (field.type === "boolean") {
        if (!boolGrid) {
          boolGrid = document.createElement("div");
          boolGrid.className = "bool-grid";
          container.appendChild(boolGrid);
        }
        genericField(boolGrid, fieldId, label, inst, key, field, current);
        continue;
      }
      boolGrid = null;
      if (field.type === "secret") {
        secretField(container, fieldId, label, inst, key);
      } else if (field.type === "actions") {
        actionsPickerField(container, fieldId, label, inst, key, current);
      } else if (key === "sensor") {
        sensorField(container, fieldId, label, inst, key, current);
      } else {
        genericField(container, fieldId, label, inst, key, field, current);
      }
    }
    return container;
  }

  // ---- widget cards ---------------------------------------------------------

  // Per-placement controls (enabled toggle, slot, page, move/resize, remove),
  // shown inside a card body once a widget has ≥1 instance on the carousel.
  function placementRow(inst, w) {
    const row = document.createElement("div");
    row.className = "inst-row" + (inst.instanceId === selectedInstanceId ? " selected" : "");
    row.addEventListener("click", () => {
      if (inst.instanceId === selectedInstanceId) return;
      selectedInstanceId = inst.instanceId;
      renderCards();
    });

    const toggleLabel = document.createElement("label");
    toggleLabel.className = "toggle";
    toggleLabel.title = "Show / hide on the carousel — does not remove it (use Remove for that)";
    const enabled = document.createElement("input");
    enabled.type = "checkbox";
    enabled.checked = inst.enabled;
    enabled.setAttribute("aria-label", "Show " + inst.instanceId + " on the carousel");
    enabled.addEventListener("change", () => {
      const next = structuredClone(config);
      next.widgets.find((x) => x.instanceId === inst.instanceId).enabled = enabled.checked;
      put(next);
    });
    const slider = document.createElement("span");
    slider.className = "slider";
    toggleLabel.append(enabled, slider);

    // Visible/Hidden tag so the show/hide toggle isn't mistaken for Remove.
    const visTag = document.createElement("span");
    visTag.className = "vis-tag";
    visTag.textContent = inst.enabled ? "Visible" : "Hidden";
    visTag.style.cssText = "font-size:11px;min-width:46px;color:var(--text-dim)";

    const slotDesc = document.createElement("span");
    slotDesc.className = "slot-desc";
    slotDesc.textContent = inst.instanceId + " · page " + (inst.page ?? 0) + " · (" +
      inst.slot.col + "," + inst.slot.row + ") " + inst.slot.cols + "×" + inst.slot.rows;

    const show = document.createElement("button");
    show.textContent = "Show on map";
    show.disabled = !w;
    show.title = "Select this placement on the page map — drag it or use arrow keys to move it";
    show.addEventListener("click", (ev) => {
      ev.stopPropagation();
      selectedInstanceId = inst.instanceId;
      renderCards();
      el("w-hero").scrollIntoView({ block: "nearest", behavior: "smooth" });
      const tile = el("w-hero").querySelector(".tile.selected");
      if (tile) tile.focus();
    });

    const remove = document.createElement("button");
    remove.textContent = "Remove";
    remove.className = "btn-danger";
    remove.title = "Delete this placement from the config (permanent)";
    remove.addEventListener("click", (ev) => {
      ev.stopPropagation();
      vardekConfirm({
        title: "Remove " + inst.instanceId + "?",
        body: "Deletes this placement and its settings.",
        confirmLabel: "Remove", danger: true,
      }).then((ok) => {
        if (!ok) return;
        const next = structuredClone(config);
        next.widgets = next.widgets.filter((x) => x.instanceId !== inst.instanceId);
        const removed = structuredClone(inst);
        put(next).then((done) => {
          if (done) vardekUndoToast("Removed " + inst.instanceId,
            () => put(ConfigEdits.restoreInstances(config, [removed])));
        });
      });
    });

    row.append(toggleLabel, visTag, slotDesc, show, remove);
    return row;
  }

  // Placed instances of widgets no longer in the library (folder removed / rename).
  // Rendered as bare rows so the owner can still remove them.
  function orphanInstances() {
    return config.widgets.filter((inst) => !widget(inst.widgetId));
  }

  let selectedWidgetId = null;     // which widget's detail pane is shown
  let selectedInstanceId = null;   // which specific placement is highlighted on the map

  function iconInfo(w) { return WidgetIcons.iconInfo(w); }

  // Top-level entry: hero page-map + sidebar list + detail pane for the selection.
  function renderCards(opts) {
    // Keep selection valid; default to first placed widget, else first in library.
    const ids = library.map((w) => w.id);
    const orphanSel = selectedWidgetId === "__orphans__" && orphanInstances().length > 0;
    if (!ids.includes(selectedWidgetId) && !orphanSel) {
      const firstPlaced = library.find((w) => config.widgets.some((i) => i.widgetId === w.id));
      selectedWidgetId = (firstPlaced || library[0] || {}).id || null;
    }
    if (selectedInstanceId &&
        !config.widgets.some((i) => i.instanceId === selectedInstanceId)) {
      selectedInstanceId = null;
    }
    renderHero();
    renderWidgetList();
    // On a config broadcast (which fires on every field the admin itself PUTs),
    // don't tear down the detail pane while the user is typing in it — that would
    // drop focus mid-edit and refetch every secret status. Direct clicks pass no
    // opts and always rebuild.
    if (opts && opts.preserveDetail && el("w-detail").contains(document.activeElement)) return;
    renderDetail();
  }

  // ---- map editor -----------------------------------------------------------
  // One interaction session at a time: a pointer drag of a tile or library row
  // (commits on release) or a sticky keyboard/click move-or-place (commits on
  // Enter or a cell click, cancels on Esc). Config broadcasts are deferred
  // while a session is live and applied when it ends, so the DOM under a drag
  // is never rebuilt mid-gesture.

  let heroGrids = [];         // [{ page, grid, cells[r][c] }] rebuilt by renderHero
  let session = null;         // { mode:'move'|'place', widgetId, instanceId, size,
                              //   page, col, row, valid, offMap, drag } — see session-reducer.js
  let dragView = null;        // { ghostEl, tileEl } — DOM-only, lives outside the session state
  let pendingConfig = null;   // broadcast that arrived mid-session

  function announce(text) { el("w-live").textContent = text; }

  function sessionName() {
    const w = widget(session.widgetId);
    return w ? w.name : session.widgetId;
  }

  function sessionCtx() { return { widgets: config.widgets, grid: config.grid }; }

  // Every session transition funnels through the pure reducer in
  // session-reducer.js — this file only wires its
  // output to the DOM. `dispatch` covers every event except COMMIT, which
  // reports a decision (apply/stay/reject) instead of just a next session —
  // see commitSession.
  function dispatch(event) {
    session = SessionReducer.nextSession(session, event, sessionCtx());
    paintSession();
  }

  function clearPaint() {
    heroGrids.forEach((h) => h.cells.forEach((rowCells) => rowCells.forEach((cell) =>
      cell.classList.remove("drop-ok", "drop-bad", "place-ok"))));
  }

  function paintSession() {
    clearPaint();
    const status = el("w-map-status");
    if (!session) { status.textContent = ""; status.classList.remove("bad"); return; }
    // Glow every origin cell the current size would fit at, on every page.
    heroGrids.forEach((h) => {
      const taken = occupiedCells(session.instanceId, h.page);
      for (let r = 0; r < config.grid.rows; r++)
        for (let c = 0; c < config.grid.columns; c++)
          if (fits(c, r, session.size, taken)) h.cells[r][c].classList.add("place-ok");
    });
    if (session.offMap) {
      status.textContent = sessionName() + " — drop over a page map";
      status.classList.remove("bad");
      return;
    }
    const h = heroGrids.find((x) => x.page === session.page);
    if (h) {
      for (let c = session.col; c < session.col + session.size.cols; c++)
        for (let r = session.row; r < session.row + session.size.rows; r++)
          if (h.cells[r] && h.cells[r][c]) {
            h.cells[r][c].classList.remove("place-ok");
            h.cells[r][c].classList.add(session.valid ? "drop-ok" : "drop-bad");
          }
    }
    status.textContent = (session.valid ? "" : "✕ won't fit — ") + sessionName() +
      " · page " + session.page + " · (" + session.col + "," + session.row + ") " +
      session.size.cols + "×" + session.size.rows +
      (session.drag ? "" : " · Enter places · Esc cancels");
    status.classList.toggle("bad", !session.valid);
  }

  // Cleanup shared by every way a session can end (commit, cancel, snap-back).
  // Doesn't itself decide whether `session` is still set — callers null it
  // (directly, or via the reducer) before or as part of calling this.
  function finishSession(canceled) {
    if (dragView) {
      dragView.ghostEl.remove();
      if (dragView.tileEl) dragView.tileEl.classList.remove("dragging");
      dragView = null;
    }
    paintSession();   // clears the status line and any painted cells
    if (pendingConfig) { config = pendingConfig; pendingConfig = null; }
    renderCards();
    if (canceled) announce("Canceled");
  }

  function endSession(canceled) {
    if (!session) return;
    session = null;
    finishSession(canceled);
  }

  function commitSession() {
    if (!session) return;
    const result = SessionReducer.nextSession(session, { type: "COMMIT" }, sessionCtx());
    session = result.session;
    const outcome = result.outcome;

    if (outcome.type === "noop") return;

    if (outcome.type === "stay") {
      announce(outcome.message);   // sticky: session stays alive to try again
      paintSession();
      return;
    }

    if (outcome.type === "reject") {
      announce("Doesn't fit there");
      finishSession(true);         // drop outside / on a blocked spot = snap back
      return;
    }

    // outcome.type === "apply"
    const base = structuredClone(pendingConfig || config);
    pendingConfig = null;
    const w = widget(outcome.widgetId);
    let doneText;
    if (outcome.mode === "place") {
      const stem = w.id.split(".").pop();
      let n = 1;
      while (base.widgets.some((x) => x.instanceId === stem + "-" + n)) n++;
      base.widgets.push({ widgetId: w.id, instanceId: stem + "-" + n, enabled: true,
                          settings: instanceDefaults(w), page: outcome.page, slot: outcome.slot });
      selectedInstanceId = stem + "-" + n;
      doneText = w.name + " placed on page " + outcome.page +
        " at column " + outcome.slot.col + ", row " + outcome.slot.row;
    } else {
      const target = base.widgets.find((x) => x.instanceId === outcome.instanceId);
      if (!target) { finishSession(true); return; }
      target.page = outcome.page; target.slot = outcome.slot;
      selectedInstanceId = outcome.instanceId;
      doneText = (w ? w.name : outcome.widgetId) + " moved to page " + outcome.page +
        ", column " + outcome.slot.col + ", row " + outcome.slot.row;
    }
    selectedWidgetId = outcome.widgetId;
    const prev = config;
    config = base;            // optimistic; the config broadcast confirms it
    finishSession(false);
    put(base).then((ok) => {
      if (ok) announce(doneText);
      else if (config === base) { config = prev; renderCards(); }
    });
  }

  function mapPosFromPoint(x, y) {
    for (const h of heroGrids) {
      const rect = h.grid.getBoundingClientRect();
      if (x < rect.left || x >= rect.right || y < rect.top || y >= rect.bottom) continue;
      return {
        page: h.page,
        col: Math.floor((x - rect.left) / rect.width * config.grid.columns),
        row: Math.floor((y - rect.top) / rect.height * config.grid.rows),
      };
    }
    return null;
  }

  // Pointer drag with a 5px threshold, so plain clicks still select. The source
  // element is never rebuilt mid-drag (broadcasts defer), so capture holds.
  function wireDrag(elem, getStart) {
    elem.addEventListener("pointerdown", (ev) => {
      if (ev.button !== 0 || session) return;
      const info = getStart();
      if (!info) return;
      const startX = ev.clientX, startY = ev.clientY;
      let started = false;
      const moveH = (mv) => {
        if (!started) {
          if (Math.abs(mv.clientX - startX) + Math.abs(mv.clientY - startY) < 5) return;
          started = true;
          try { elem.setPointerCapture(ev.pointerId); } catch (e) {}
          const ghost = document.createElement("div");
          ghost.className = "drag-ghost";
          ghost.style.background = info.grad;
          ghost.textContent = info.emoji;
          document.body.appendChild(ghost);
          if (info.tileEl) info.tileEl.classList.add("dragging");
          dragView = { ghostEl: ghost, tileEl: info.tileEl || null };
          dispatch({ type: "START", opts: { mode: info.mode, widgetId: info.widgetId,
                     instanceId: info.instanceId || null, size: info.size,
                     page: info.page, col: info.col, row: info.row, drag: true } });
        }
        dragView.ghostEl.style.left = (mv.clientX - 15) + "px";
        dragView.ghostEl.style.top = (mv.clientY - 15) + "px";
        const pos = mapPosFromPoint(mv.clientX, mv.clientY);
        if (pos) dispatch({ type: "MOVE_TO", page: pos.page, col: pos.col, row: pos.row });
        else dispatch({ type: "OFF_MAP" });
      };
      const finish = (commit) => {
        elem.removeEventListener("pointermove", moveH);
        elem.removeEventListener("pointerup", upH);
        elem.removeEventListener("pointercancel", cancelH);
        if (!started) return;
        if (commit) commitSession(); else endSession(true);
      };
      const upH = () => finish(true);
      const cancelH = () => finish(false);
      elem.addEventListener("pointermove", moveH);
      elem.addEventListener("pointerup", upH);
      elem.addEventListener("pointercancel", cancelH);
    });
  }

  function moveSessionBy(dc, dr) {
    dispatch({ type: "MOVE_BY", dc, dr });
  }

  const ARROWS = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] };

  function tileKeydown(ev, inst) {
    if (ARROWS[ev.key]) {
      ev.preventDefault();
      if (!session) {
        dispatch({ type: "START", opts: { mode: "move", widgetId: inst.widgetId, instanceId: inst.instanceId,
                   size: { cols: inst.slot.cols, rows: inst.slot.rows },
                   page: inst.page ?? 0, col: inst.slot.col, row: inst.slot.row, drag: false } });
      }
      moveSessionBy(ARROWS[ev.key][0], ARROWS[ev.key][1]);
    } else if ((ev.key === "PageDown" || ev.key === "PageUp") && session && !session.drag) {
      ev.preventDefault();
      dispatch({ type: "PAGE_JUMP", direction: ev.key === "PageDown" ? 1 : -1 });
    } else if (ev.key === "Enter" && session && !session.drag) {
      ev.preventDefault();
      commitSession();
    }
  }

  // Place mode has no tile to focus; drive it (and Esc for any sticky session)
  // from the document.
  document.addEventListener("keydown", (ev) => {
    if (!session || session.drag) return;
    if (ev.key === "Escape") { ev.preventDefault(); endSession(true); return; }
    if (session.mode !== "place") return;
    if (ARROWS[ev.key]) { ev.preventDefault(); moveSessionBy(ARROWS[ev.key][0], ARROWS[ev.key][1]); }
    else if (ev.key === "Enter") { ev.preventDefault(); commitSession(); }
  });

  // Click-to-place entry: highlights every fitting cell; click or Enter commits.
  function startPlace(w) {
    if (session) endSession(true);
    const start = firstFreeSlot(w.sizes[0]);
    dispatch({ type: "START", opts: { mode: "place", widgetId: w.id, instanceId: null, size: w.sizes[0],
               page: start ? start.page : 0,
               col: start ? start.slot.col : 0, row: start ? start.slot.row : 0, drag: false } });
    announce("Choose a spot for " + w.name +
      ": click a highlighted cell, or use arrow keys and Enter.");
    el("w-hero").scrollIntoView({ block: "nearest", behavior: "smooth" });
  }

  // Resize: the allowed manifest spans as chips under the selected tile's map.
  function sizeChips(inst, w) {
    const wrap = document.createElement("div");
    wrap.className = "size-chips";
    const label = document.createElement("span");
    label.className = "sub";
    label.textContent = "Size";
    wrap.appendChild(label);
    const taken = occupiedCells(inst.instanceId, inst.page ?? 0);
    w.sizes.forEach((size) => {
      const chip = document.createElement("button");
      chip.type = "button";
      chip.textContent = size.cols + "×" + size.rows;
      const current = size.cols === inst.slot.cols && size.rows === inst.slot.rows;
      if (current) chip.classList.add("active");
      const ok = current || fits(inst.slot.col, inst.slot.row, size, taken);
      if (!ok) { chip.disabled = true; chip.title = "No room at the current position"; }
      chip.setAttribute("aria-label", "Resize " + w.name + " to " + size.cols + " by " + size.rows +
        (current ? " (current size)" : ok ? "" : " — no room at the current position"));
      if (!current && ok) chip.addEventListener("click", () => {
        const next = structuredClone(config);
        const target = next.widgets.find((x) => x.instanceId === inst.instanceId);
        if (!target) return;
        target.slot = { col: inst.slot.col, row: inst.slot.row, cols: size.cols, rows: size.rows };
        put(next).then((ok2) => {
          if (ok2) announce(w.name + " resized to " + size.cols + "×" + size.rows);
        });
      });
      wrap.appendChild(chip);
    });
    return wrap;
  }

  // Visual map: one mini grid per carousel page + a dashed "new page" target,
  // so a drag can always create the next page.
  function renderHero() {
    const root = el("w-hero");
    const hadFocus = root.contains(document.activeElement);
    root.innerHTML = "";
    heroGrids = [];
    const cols = config.grid.columns, rows = config.grid.rows;
    const maxPage = config.widgets.reduce((m, w) => Math.max(m, w.page ?? 0), 0);
    let focusEl = null;
    for (let page = 0; page <= maxPage + 1; page++) {
      const isNew = page === maxPage + 1;
      const box = document.createElement("div");
      box.className = "hero-page" + (isNew ? " new-page" : "");
      const title = document.createElement("div");
      title.className = "hp-title";
      title.textContent = isNew ? "New page" : "Page " + page;
      box.appendChild(title);

      const grid = document.createElement("div");
      grid.className = "hero-grid";
      grid.style.gridTemplateColumns = "repeat(" + cols + ", 40px)";
      grid.style.gridTemplateRows = "repeat(" + rows + ", 34px)";
      // Explicitly place the background cells so the tiles (also explicit) can
      // overlap them without pushing anything into a phantom implicit row.
      const cells = [];
      for (let r = 0; r < rows; r++) {
        cells.push([]);
        for (let c = 0; c < cols; c++) {
          const cell = document.createElement("div");
          cell.className = "cell";
          cell.style.gridColumn = (c + 1); cell.style.gridRow = (r + 1);
          cell.addEventListener("mouseenter", () => {
            if (session && !session.drag) dispatch({ type: "MOVE_TO", page, col: c, row: r });
          });
          cell.addEventListener("click", () => {
            if (session && !session.drag) {
              dispatch({ type: "MOVE_TO", page, col: c, row: r });
              commitSession();
            }
          });
          grid.appendChild(cell);
          cells[r].push(cell);
        }
      }
      config.widgets.filter((inst) => (inst.page ?? 0) === page).forEach((inst) => {
        const w = widget(inst.widgetId);
        const tile = document.createElement("button");
        tile.type = "button";
        tile.className = "tile" + (w ? "" : " disabled") +
          (inst.instanceId === selectedInstanceId ? " selected" : "");
        tile.style.gridColumn = (inst.slot.col + 1) + " / span " + inst.slot.cols;
        tile.style.gridRow = (inst.slot.row + 1) + " / span " + inst.slot.rows;
        if (w) tile.style.background = iconInfo(w).grad;
        if (!inst.enabled) tile.style.opacity = "0.4";
        tile.textContent = w ? iconInfo(w).emoji : "!";
        const desc = (w ? w.name : inst.widgetId) + " · " + inst.instanceId +
          " · page " + page + " (" + inst.slot.col + "," + inst.slot.row + ") " +
          inst.slot.cols + "×" + inst.slot.rows + (inst.enabled ? "" : " · hidden");
        tile.title = desc;
        tile.setAttribute("aria-label",
          desc + ". Arrow keys move, Enter places, Escape cancels.");
        tile.addEventListener("click", () => {
          if (session) return;   // cell handlers own clicks during a session
          selectedInstanceId = inst.instanceId;
          selectedWidgetId = w ? w.id : "__orphans__";
          renderCards();
        });
        tile.addEventListener("keydown", (ev) => tileKeydown(ev, inst));
        if (w) {
          wireDrag(tile, () => ({
            mode: "move", widgetId: w.id, instanceId: inst.instanceId,
            size: { cols: inst.slot.cols, rows: inst.slot.rows },
            page, col: inst.slot.col, row: inst.slot.row,
            emoji: iconInfo(w).emoji, grad: iconInfo(w).grad, tileEl: tile,
          }));
        }
        if (inst.instanceId === selectedInstanceId) focusEl = tile;
        grid.appendChild(tile);
      });
      box.appendChild(grid);
      heroGrids.push({ page, grid, cells });

      const selInst = config.widgets.find((i) => i.instanceId === selectedInstanceId);
      if (selInst && (selInst.page ?? 0) === page) {
        const selW = widget(selInst.widgetId);
        if (selW && selW.sizes.length > 1) box.appendChild(sizeChips(selInst, selW));
      }
      root.appendChild(box);
    }
    if (hadFocus && focusEl) focusEl.focus();
  }

  // Sidebar: every library widget, placed ones flagged; click selects.
  let libFilter = "";
  el("w-filter").addEventListener("input", () => {
    libFilter = el("w-filter").value.trim().toLowerCase();
    renderWidgetList();
  });

  function renderWidgetList() {
    const root = el("w-list");
    root.innerHTML = "";
    const shown = libFilter
      ? library.filter((w) => (w.name + " " + w.id).toLowerCase().includes(libFilter))
      : library;
    if (libFilter && !shown.length) {
      const none = document.createElement("div");
      none.className = "w-nomatch";
      none.textContent = "No widgets match “" + el("w-filter").value.trim() + "”";
      root.appendChild(none);
    }
    shown.forEach((w) => {
      const insts = config.widgets.filter((i) => i.widgetId === w.id);
      const item = document.createElement("button");
      item.type = "button";
      item.className = "w-li" + (w.id === selectedWidgetId ? " selected" : "");
      item.setAttribute("aria-label", w.name + ", " +
        (insts.length ? insts.length + " on carousel" : "not on carousel"));
      const info = iconInfo(w);
      const icon = document.createElement("div");
      icon.className = "icon-tile";
      icon.textContent = info.emoji;
      icon.style.background = insts.length ? info.grad : "var(--row-alt)";
      if (!insts.length) icon.style.opacity = "0.55";
      const title = document.createElement("div");
      title.className = "li-name";
      title.textContent = w.name;
      const meta = document.createElement("div");
      meta.className = "li-meta";
      meta.textContent = "v" + w.version + " · " + w.source + (w.macAccess ? " · Mac access" : "");
      const namewrap = document.createElement("div");
      namewrap.style.cssText = "flex:1;min-width:0";
      namewrap.append(title, meta);
      const count = document.createElement("span");
      count.className = "li-count" + (insts.length ? "" : " off");
      count.textContent = insts.length ? insts.length + " on" : "off";
      item.append(icon, namewrap, count);
      item.addEventListener("click", () => {
        if (session) { endSession(true); return; }
        selectedWidgetId = w.id;
        selectedInstanceId = insts.length ? insts[0].instanceId : null;
        renderCards();
      });
      // Dragging a library row onto a page map places a new instance there.
      if (w.sizes && w.sizes.length) {
        wireDrag(item, () => ({
          mode: "place", widgetId: w.id, size: w.sizes[0],
          page: 0, col: 0, row: 0, emoji: info.emoji, grad: info.grad,
        }));
      }
      root.appendChild(item);
    });

    const orphans = orphanInstances();
    if (orphans.length) {
      const item = document.createElement("button");
      item.type = "button";
      item.className = "w-li" + (selectedWidgetId === "__orphans__" ? " selected" : "");
      item.setAttribute("aria-label", orphans.length + " placements not in the library");
      item.innerHTML = '<div class="icon-tile" style="background:var(--row-alt)">⚠️</div>' +
        '<div style="flex:1;min-width:0"><div class="li-name">Not in library</div></div>' +
        '<span class="li-count">' + orphans.length + '</span>';
      item.addEventListener("click", () => { selectedWidgetId = "__orphans__"; renderCards(); });
      root.appendChild(item);
    }
  }

  // The second grant: lets the widget's own program run on this Mac (docs/adr/0006).
  function macAccessControl(w) {
    const row = document.createElement("div");
    const state = document.createElement("span");
    state.className = "sub";
    state.textContent = "Mac access: " + (w.macAccess ? "on" : "off") + " ";
    const button = document.createElement("button");
    button.textContent = w.macAccess ? "Turn off Mac access" : "Turn on Mac access…";
    button.addEventListener("click", async () => {
      if (!w.macAccess && !(await vardekConfirm(MacAccess.warning(w)))) return;
      try {
        await widgetRequest("/api/widgets/" + encodeURIComponent(w.id) + "/mac-access", w.macAccess
          ? { method: "DELETE", headers: { ...RELAY, "X-Vardek-Installation": w.installationID } }
          : { method: "POST", headers: { ...RELAY, "Content-Type": "application/json" },
              body: JSON.stringify({ installationID: w.installationID }) });
        showError(null);
        await loadLibrary();
      } catch (err) {
        // A change that failed or timed out can still have taken effect: show what is true now.
        await loadLibrary().catch(() => {});
        showError(err.message);
      }
    });
    row.append(state, button);
    return row;
  }

  function permissionReview(w) {
    const box = document.createElement("div");
    box.className = "w-card-body";
    const detail = document.createElement("div");
    detail.className = "sub";
    const permissions = w.permissions || {};
    const destinations = permissions.proxy || [];
    const keys = permissions.secrets || [];
    detail.textContent = "ID: " + w.id + " · Source: " + w.source +
      " · " + (w.approved ? "Approved" : "Changed or unapproved") +
      " · Destinations: " + (destinations.length ? destinations.join(", ") : "none") +
      " · Requested secret keys: " + (keys.length ? keys.join(", ") : "none");
    box.appendChild(detail);
    if (w.source !== "user") return box;
    const action = document.createElement("button");
    action.textContent = w.approved ? "Revoke approval" : "Approve installation";
    action.addEventListener("click", async () => {
      // Approval grants network + secret access to this exact installation;
      // spell out what is being granted or withdrawn before doing it.
      const summary = "ID: " + w.id + "\nSource: user add-on" +
        "\nInstallation: " + String(w.installationID).slice(0, 12) + "…" +
        "\nCan contact: " + (destinations.length ? destinations.join(", ") : "nothing") +
        "\nSecret keys: " + (keys.length ? keys.join(", ") : "none");
      const ok = await vardekConfirm(w.approved ? {
        title: "Revoke approval for " + w.name + "?",
        body: summary + "\n\nThe widget stops loading and loses network and secret access until you approve it again. " +
          (keys.length ? "The secrets saved for this installation (" + keys.join(", ") + ") are deleted; you will enter them again if you approve it later."
                       : "It has no saved secrets."),
        confirmLabel: "Revoke", danger: true,
      } : {
        title: "Approve " + w.name + "?",
        body: summary + "\n\nApproval covers only this exact installation; any change to its files needs approval again. Secrets saved for older installations of this add-on are deleted." +
          (permissions.helper ? "\n\nThis widget also asks for Mac access. It stays off unless you turn it on separately." : ""),
        confirmLabel: "Approve",
      });
      if (!ok) return;
      try {
        const url = "/api/widgets/" + encodeURIComponent(w.id);
        await widgetRequest(url + (w.approved ? "/approval" : "/approve"),
          w.approved
            ? { method: "DELETE", headers: { ...RELAY, "X-Vardek-Installation": w.installationID } }
            : { method: "POST", headers: { ...RELAY, "Content-Type": "application/json" },
                body: JSON.stringify({ installationID: w.installationID }) });
        showError(null);
        await loadLibrary();
      } catch (err) {
        // A change that failed or timed out can still have taken effect: show what is true now.
        await loadLibrary().catch(() => {});
        showError(err.message);
      }
    });
    box.appendChild(action);
    if (w.approved && permissions.helper) box.appendChild(macAccessControl(w));
    if (w.approved) {
      fetchSecretStatus(w).then((status) => {
        if (widget(w.id)?.installationID !== w.installationID) return;
        const legacy = status.legacyKeys || [];
        if (!legacy.length) return;
        const migrate = document.createElement("button");
        migrate.textContent = "Migrate legacy secrets";
        migrate.addEventListener("click", async () => {
          const ok = await vardekConfirm({
            title: "Migrate secrets to " + w.id + "?",
            body: "Approved installation: " + w.installationID +
              ". Destinations: " + (destinations.length ? destinations.join(", ") : "none") +
              ". Keys to copy: " + legacy.join(", ") + ".",
            confirmLabel: "Migrate",
          });
          if (!ok) return;
          try {
            await widgetRequest("/api/widgets/" + encodeURIComponent(w.id) + "/migrate-secrets", {
              method: "POST", headers: { ...RELAY, "Content-Type": "application/json" },
              body: JSON.stringify({ installationID: w.installationID }),
            });
            secretStatusCache.delete(statusKey(w));
            showError(null);
            await loadLibrary();
          } catch (err) { showError(err.message); }
        });
        box.appendChild(migrate);
      }).catch((err) => showError(err.message));
    }
    return box;
  }

  // Detail pane: the selected widget's full card (toggle, placements, settings).
  function renderDetail() {
    const root = el("w-detail");
    root.innerHTML = "";

    if (selectedWidgetId === "__orphans__") {
      root.innerHTML = '<div class="w-card-head"><div class="w-icon icon-tile" ' +
        'style="background:var(--row-alt)">⚠️</div><div class="w-title">' +
        '<div class="w-name">Not in library</div>' +
        '<div class="w-badges"><span class="w-badge">orphaned placements</span></div></div></div>';
      const body = document.createElement("div");
      body.className = "w-card-body";
      orphanInstances().forEach((inst) => body.appendChild(placementRow(inst, null)));
      root.appendChild(body);
      return;
    }

    const w = widget(selectedWidgetId);
    if (!w) { root.innerHTML = '<div class="w-empty">Select a widget.</div>'; return; }
    const insts = config.widgets.filter((i) => i.widgetId === w.id);
    const placed = insts.length > 0;
    const info = iconInfo(w);

    const head = document.createElement("div");
    head.className = "w-card-head";
    const icon = document.createElement("div");
    icon.className = "w-icon icon-tile";
    icon.textContent = info.emoji;
    icon.style.background = placed ? info.grad : "var(--row-alt)";
    if (!placed) icon.style.opacity = "0.55";
    const title = document.createElement("div");
    title.className = "w-title";
    const name = document.createElement("div");
    name.className = "w-name";
    name.textContent = w.name;
    const badges = document.createElement("div");
    badges.className = "w-badges";
    const b = (text) => {
      const span = document.createElement("span");
      span.className = "w-badge";
      span.textContent = text;
      return span;
    };
    const enabledCount = insts.filter((i) => i.enabled).length;
    const hiddenCount = insts.length - enabledCount;
    badges.replaceChildren(b("v" + w.version), b(w.source),
      ...(placed
        ? [b(enabledCount + " on carousel"), ...(hiddenCount ? [b(hiddenCount + " hidden")] : [])]
        : [b("off")]));
    title.append(name, badges);
    const toggle = document.createElement("label");
    toggle.className = "toggle";
    toggle.title = placed ? "Remove from carousel" : "Add to carousel";
    const cb = document.createElement("input");
    cb.type = "checkbox";
    cb.checked = placed;
    cb.setAttribute("aria-label", placed
      ? "Remove " + w.name + " from the carousel (asks first)"
      : "Add " + w.name + " to the carousel");
    cb.addEventListener("change", () => { cb.checked ? addInstance(w) : removeAll(w); });
    const slider = document.createElement("span");
    slider.className = "slider";
    toggle.append(cb, slider);
    head.append(icon, title, toggle);
    root.appendChild(head);
    root.appendChild(permissionReview(w));

    if (placed) {
      const body = document.createElement("div");
      body.className = "w-card-body";
      insts.forEach((inst) => {
        body.appendChild(placementRow(inst, w));
        if (Object.keys(w.settingsSchema || {}).length) {
          body.appendChild(settingsForm(inst, w.settingsSchema));
        }
      });
      const addMore = document.createElement("button");
      addMore.className = "w-addmore";
      addMore.textContent = "+ Place another on the map…";
      addMore.addEventListener("click", () => startPlace(w));
      body.appendChild(addMore);
      root.appendChild(body);
    } else {
      if (w.description) {
        const desc = document.createElement("div");
        desc.className = "w-desc";
        desc.textContent = w.description;
        root.appendChild(desc);
      }
      const place = document.createElement("button");
      place.textContent = "Place on map…";
      place.style.marginTop = "10px";
      place.addEventListener("click", () => startPlace(w));
      root.appendChild(place);
    }
  }

  // ---- add / library / scan errors -----------------------------------------

  function renderScanErrors() {
    const root = el("w-scan-errors");
    root.innerHTML = "";
    scanErrors.forEach((e) => {
      const line = document.createElement("div");
      line.className = "error";
      line.textContent = "skipped " + e.source + "/" + e.folder + ": " + e.reason;
      root.appendChild(line);
    });
  }

  el("w-rescan").addEventListener("click", () => {
    fetch("/api/widgets/rescan", { method: "POST", headers: RELAY })
      .then(loadLibrary)
      .then(() => {
        vardekSaved("Rescanned · " + library.length + " widgets");
        announce("Library rescanned: " + library.length + " widgets" +
          (scanErrors.length ? ", " + scanErrors.length + " skipped" : ""));
      })
      .catch(() => showError("daemon unreachable"));
  });
  el("w-reveal").addEventListener("click", () => {
    fetch("/api/widgets/reveal", { method: "POST", headers: RELAY })
      .catch(() => showError("daemon unreachable"));
  });

  function loadLibrary() {
    return fetch("/api/widgets").then((r) => r.json()).then((body) => {
      library = body.widgets; scanErrors = body.errors;
      secretStatusCache.clear();
      renderScanErrors();
      if (config) renderCards();
    });
  }

  function syncIntervalInput() {
    if (document.activeElement === el("w-interval")) return;
    el("w-interval").value = config.carousel ? config.carousel.intervalSec : "";
  }

  // ---- profiles (Phase 10) --------------------------------------------------

  function syncProfileControls() {
    const select = el("p-select");
    if (document.activeElement === select) return;
    select.innerHTML = "";
    const none = document.createElement("option");
    none.value = ""; none.textContent = "— live layout —";
    select.appendChild(none);
    (config.profiles || []).forEach((p) => {
      const option = document.createElement("option");
      option.value = p.name; option.textContent = p.name;
      option.selected = p.name === config.activeProfile;
      select.appendChild(option);
    });
    el("p-delete").hidden = !(config.profiles || []).length;
  }

  const resetProfileSelect = () => {
    el("p-select").value = config.activeProfile || "";
  };

  // One-click switch; the undo toast is the safety net (no confirm dialog —
  // switching profiles is the most-repeated action and undo already covers it).
  el("p-select").addEventListener("change", () => {
    const name = el("p-select").value;
    if (!name || name === config.activeProfile) { resetProfileSelect(); return; }
    const prev = structuredClone(config);
    fetch("/api/profiles/" + encodeURIComponent(name) + "/activate",
          { method: "POST", headers: RELAY })
      .then((r) => {
        if (r.status !== 204) { showError("profile activate: HTTP " + r.status); return; }
        vardekUndoToast("Profile “" + name + "” activated — layout replaced",
          () => put(ConfigEdits.restoreLayout(config, prev)));
      })
      .catch((err) => showError(err.message || String(err)));
  });

  el("p-save").addEventListener("click", () => {
    vardekPrompt({
      title: "Save layout as profile",
      body: "Saves the current layout and rotation under this name.",
      input: config.activeProfile || "",
      confirmLabel: "Save",
      validate: (v) => {
        const exists = (config.profiles || []).some((p) => p.name === v.trim());
        // Mirrors the daemon's profile-name rule (names travel in a URL path segment).
        const unroutable = /[\/\\\u0000-\u001f\u007f-\u009f]/.test(v);
        vardekDialogWarn(unroutable ? "A profile name can’t contain / or \\ or control characters."
          : exists ? "Replaces the existing profile “" + v.trim() + "”." : "");
      },
    }).then((name) => {
      if (!name) return;
      const next = structuredClone(config);
      next.profiles = next.profiles || [];
      const snapshot = { name, widgets: structuredClone(next.widgets),
                         carousel: structuredClone(next.carousel) };
      const existing = next.profiles.findIndex((p) => p.name === name);
      if (existing >= 0) next.profiles[existing] = snapshot;
      else next.profiles.push(snapshot);
      next.activeProfile = name;
      put(next);
    });
  });

  el("p-delete").addEventListener("click", () => {
    const name = el("p-select").value;
    if (!name) return;
    vardekConfirm({
      title: "Delete profile “" + name + "”?",
      body: "The live layout is unaffected.",
      confirmLabel: "Delete", danger: true,
    }).then((ok) => {
      if (!ok) return;
      const deleted = structuredClone((config.profiles || []).find((p) => p.name === name));
      const wasActive = config.activeProfile === name;
      const next = structuredClone(config);
      next.profiles = (next.profiles || []).filter((p) => p.name !== name);
      if (next.activeProfile === name) delete next.activeProfile;
      put(next).then((done) => {
        if (done && deleted) vardekUndoToast("Deleted profile “" + name + "”",
          () => put(ConfigEdits.restoreProfile(config, deleted, wasActive)));
      });
    });
  });

  el("w-interval").addEventListener("change", () => {
    if (el("w-interval").value === "") return;
    const next = structuredClone(config);
    next.carousel = next.carousel || {};
    next.carousel.intervalSec = Number(el("w-interval").value);
    put(next);
  });

  window.addEventListener("vardek:config", (event) => {
    if (session) { pendingConfig = event.detail; return; }   // never rebuild mid-gesture
    config = event.detail;
    renderCards({ preserveDetail: true });
    syncIntervalInput();
    syncProfileControls();
  });

  Promise.all([
    window.vardekConfig.load().then((c) => { config = c; }),
    loadLibrary(),
  ]).then(() => { renderCards(); syncIntervalInput(); syncProfileControls(); })
    .catch(() => showError("daemon unreachable"));
})();
