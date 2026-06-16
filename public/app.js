const saveBindingsContainer = document.querySelector("#automation-bindings");
const directBindingsContainer = document.querySelector("#direct-automation-bindings");
const uploadBindingsContainer = document.querySelector("#upload-automation-bindings");
const addSaveBindingButton = document.querySelector("#add-binding-button");
const addDirectBindingButton = document.querySelector("#add-direct-binding-button");
const addUploadBindingButton = document.querySelector("#add-upload-binding-button");
const automationEnabledInput = document.querySelector("#automation-enabled");
const saveConfigButton = document.querySelector("#save-config-button");
const startListenerButton = document.querySelector("#start-listener-button");
const stopListenerButton = document.querySelector("#stop-listener-button");
const automationStatus = document.querySelector("#automation-status");
const listenerBadge = document.querySelector("#listener-badge");
const saveBindingCount = document.querySelector("#save-binding-count");
const directBindingCount = document.querySelector("#direct-binding-count");
const uploadBindingCount = document.querySelector("#upload-binding-count");
const autoStartState = document.querySelector("#auto-start-state");
const hotkeySummary = document.querySelector("#hotkey-summary");
const dirtyState = document.querySelector("#dirty-state");
const refreshLogsButton = document.querySelector("#refresh-logs-button");
const automationLogs = document.querySelector("#automation-logs");
const logPath = document.querySelector("#log-path");

const DEFAULT_SAVE_BINDING = {
  hotkey: "Ctrl+Alt+Shift+P",
  filenameTemplate: "clipboard-export-{timestamp}"
};

const DEFAULT_DIRECT_BINDING = {
  hotkey: "",
  filenameTemplate: "clipboard-direct-{timestamp}",
  savePath: "",
  openAfterSave: false
};

const DEFAULT_UPLOAD_BINDING = {
  hotkey: "",
  filenameTemplate: "clipboard-upload-{timestamp}"
};

const bindingSections = {
  save: {
    container: saveBindingsContainer,
    countElement: saveBindingCount,
    allowEmpty: true,
    defaultBinding: DEFAULT_SAVE_BINDING,
    indexLabel: "Save",
    describePreview(preview) {
      return `Saves as ${preview}`;
    }
  },
  direct: {
    container: directBindingsContainer,
    countElement: directBindingCount,
    allowEmpty: true,
    defaultBinding: DEFAULT_DIRECT_BINDING,
    indexLabel: "Direct",
    hasSavePath: true,
    hasOpenAfterSave: true,
    describePreview(preview, savePath, openAfterSave) {
      const openCopy = openAfterSave ? " and opens it" : "";

      if (savePath) {
        return `Saves ${preview} to ${savePath}${openCopy}`;
      }

      return `Saves ${preview} to the configured folder${openCopy}`;
    }
  },
  upload: {
    container: uploadBindingsContainer,
    countElement: uploadBindingCount,
    allowEmpty: true,
    defaultBinding: DEFAULT_UPLOAD_BINDING,
    indexLabel: "Upload",
    describePreview(preview) {
      return `Saves and uploads ${preview} through the open file dialog`;
    }
  }
};

function getTimestampPreview() {
  const now = new Date();
  const pad = (value) => String(value).padStart(2, "0");

  return {
    timestamp: `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}_${pad(now.getHours())}-${pad(now.getMinutes())}-${pad(now.getSeconds())}`,
    date: `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`,
    time: `${pad(now.getHours())}-${pad(now.getMinutes())}-${pad(now.getSeconds())}`
  };
}

function previewFilenameTemplate(template) {
  const values = getTimestampPreview();
  const expanded = (template || DEFAULT_SAVE_BINDING.filenameTemplate)
    .replaceAll("{timestamp}", values.timestamp)
    .replaceAll("{date}", values.date)
    .replaceAll("{time}", values.time)
    .trim();

  const cleaned = expanded
    .replace(/[<>:"/\\|?*\u0000-\u001f]/g, "-")
    .replace(/\s+/g, " ")
    .slice(0, 120);

  if (!cleaned) {
    return "export.pdf";
  }

  return cleaned.toLowerCase().endsWith(".pdf") ? cleaned : `${cleaned}.pdf`;
}

function setDirty(nextDirty) {
  dirtyState.textContent = nextDirty
    ? "You have unsaved binding changes."
    : "Saved configuration is in sync.";
  dirtyState.classList.toggle("dirty", nextDirty);
}

function setAutomationBusyState(isBusy, button, pendingLabel, idleLabel) {
  button.disabled = isBusy;
  button.textContent = isBusy ? pendingLabel : idleLabel;
}

function renderListenerStatus(status) {
  listenerBadge.textContent = status.running
    ? "Listener Running"
    : "Listener Stopped";
  listenerBadge.classList.toggle("listener-running", Boolean(status.running));
  listenerBadge.classList.toggle("listener-stopped", !status.running);

  automationStatus.textContent =
    status.lastMessage || "Listener has not been started yet.";

  if (Array.isArray(status.hotkeys) && status.hotkeys.length > 0) {
    hotkeySummary.textContent = status.hotkeys.join(", ");
  } else if (status.hotkeySummary) {
    hotkeySummary.textContent = status.hotkeySummary;
  } else {
    hotkeySummary.textContent = "No hotkeys configured";
  }
}

function formatLogDate(value) {
  if (!value) {
    return "Unknown time";
  }

  const date = new Date(value);
  if (Number.isNaN(date.getTime())) {
    return value;
  }

  return date.toLocaleString();
}

function renderAutomationLogs(payload) {
  const entries = Array.isArray(payload.entries) ? payload.entries : [];
  logPath.textContent = payload.path ? payload.path : "";
  automationLogs.replaceChildren();

  if (entries.length === 0) {
    const empty = document.createElement("p");
    empty.className = "empty-log";
    empty.textContent = "No warnings or errors logged yet.";
    automationLogs.append(empty);
    return;
  }

  for (const entry of entries) {
    const item = document.createElement("article");
    item.className = `log-entry log-${entry.level === "warning" ? "warning" : "error"}`;

    const meta = document.createElement("p");
    meta.className = "log-meta";
    meta.textContent = `${formatLogDate(entry.timestamp)} · ${entry.source || "automation"} · ${entry.level || "error"}`;

    const message = document.createElement("p");
    message.className = "log-message";
    message.textContent = entry.message || "Automation warning/error";

    const cause = document.createElement("p");
    cause.className = "log-cause";
    cause.textContent = entry.cause || "Cause was not provided.";

    const details = document.createElement("details");
    details.className = "log-details";
    const summary = document.createElement("summary");
    summary.textContent = "Details";
    const pre = document.createElement("pre");
    pre.textContent = JSON.stringify(
      {
        context: entry.context,
        clipboard: entry.clipboard,
        error: entry.error,
        raw: entry.raw
      },
      null,
      2
    );
    details.append(summary, pre);

    item.append(meta, message, cause, details);
    automationLogs.append(item);
  }
}

async function refreshAutomationLogs() {
  const response = await fetch("/api/automation/logs?limit=20");
  const payload = await response.json().catch(() => ({}));

  if (!response.ok) {
    throw new Error(payload.error || "Unable to load automation logs.");
  }

  renderAutomationLogs(payload);
}

function updateBindingRowMeta(row, section, index) {
  row.querySelector(".binding-index").textContent =
    `${section.indexLabel} ${String(index + 1).padStart(2, "0")}`;

  const templateValue = row.querySelector('[data-field="filename-template"]').value;
  const savePathValue = section.hasSavePath
    ? row.querySelector('[data-field="save-path"]').value.trim()
    : "";
  const openAfterSave = section.hasOpenAfterSave
    ? row.querySelector('[data-field="open-after-save"]').checked
    : false;
  const preview = previewFilenameTemplate(templateValue);
  row.querySelector(".binding-preview").textContent = section.describePreview(
    preview,
    savePathValue,
    openAfterSave
  );
}

function getSectionRows(section) {
  return [...section.container.querySelectorAll(".binding-row")];
}

function ensureRequiredBinding(section) {
  if (!section.allowEmpty && getSectionRows(section).length === 0) {
    section.container.append(createBindingRow(section, section.defaultBinding));
  }
}

function syncBindingSummary() {
  const allHotkeys = [];

  for (const section of Object.values(bindingSections)) {
    ensureRequiredBinding(section);
    const rows = getSectionRows(section);

    section.countElement.textContent = String(rows.length);
    for (const [index, row] of rows.entries()) {
      updateBindingRowMeta(row, section, index);
      const removeButton = row.querySelector(".remove-binding-button");
      const isLocked = !section.allowEmpty && rows.length <= 1;

      removeButton.disabled = isLocked;
      removeButton.title = isLocked
        ? "At least one save-only hotkey is required."
        : "Remove this hotkey pair";

      const hotkey = row.querySelector('[data-field="hotkey"]').value.trim();
      if (hotkey) {
        allHotkeys.push(hotkey);
      }
    }
  }

  hotkeySummary.textContent = allHotkeys.join(", ") || "No hotkeys configured";
}

function createBindingRow(section, binding = {}) {
  const row = document.createElement("article");
  row.className = "binding-row";
  row.innerHTML = `
    <div class="binding-topline">
      <span class="binding-index">${section.indexLabel} 01</span>
      <button type="button" class="ghost utility-button remove-binding-button">
        Remove
      </button>
    </div>

    <div class="${section.hasSavePath ? "binding-grid binding-grid-direct" : "binding-grid"}">
      <label class="field">
        <span>Hotkey</span>
        <input
          type="text"
          data-field="hotkey"
          autocomplete="off"
          placeholder="Ctrl+Alt+Shift+P"
        />
      </label>

      <label class="field">
        <span>Filename Template</span>
        <input
          type="text"
          data-field="filename-template"
          autocomplete="off"
          placeholder="clipboard-export-{timestamp}"
        />
      </label>

      ${section.hasSavePath
        ? `<label class="field field-path">
            <span>Save Path</span>
            <input
              type="text"
              data-field="save-path"
              autocomplete="off"
              placeholder="D:\\Exports"
            />
          </label>`
        : ""}

      ${section.hasOpenAfterSave
        ? `<label class="inline-check field-open-after-save">
            <input
              type="checkbox"
              data-field="open-after-save"
            />
            <span>Open saved PDF after save</span>
          </label>`
        : ""}
    </div>

    <p class="binding-preview"></p>
  `;

  row.querySelector('[data-field="hotkey"]').value =
    binding.hotkey ?? section.defaultBinding.hotkey;
  row.querySelector('[data-field="filename-template"]').value =
    binding.filenameTemplate ?? section.defaultBinding.filenameTemplate;

  if (section.hasSavePath) {
    row.querySelector('[data-field="save-path"]').value =
      binding.savePath ?? section.defaultBinding.savePath;
  }

  if (section.hasOpenAfterSave) {
    row.querySelector('[data-field="open-after-save"]').checked = Boolean(
      binding.openAfterSave ?? section.defaultBinding.openAfterSave
    );
  }

  for (const input of row.querySelectorAll("input")) {
    input.addEventListener("input", () => {
      syncBindingSummary();
      setDirty(true);
    });
  }

  row.querySelector(".remove-binding-button").addEventListener("click", () => {
    row.remove();
    ensureRequiredBinding(section);
    syncBindingSummary();
    setDirty(true);
  });

  updateBindingRowMeta(row, section, getSectionRows(section).length);
  return row;
}

function renderBindingSection(section, bindings) {
  section.container.replaceChildren();

  const nextBindings =
    Array.isArray(bindings) && bindings.length > 0
      ? bindings
      : section.allowEmpty
        ? []
        : [section.defaultBinding];

  for (const binding of nextBindings) {
    section.container.append(createBindingRow(section, binding));
  }

  ensureRequiredBinding(section);
}

function readBindingSection(section) {
  return getSectionRows(section).map((row) => {
    const binding = {
      hotkey: row.querySelector('[data-field="hotkey"]').value.trim(),
      filenameTemplate: row
        .querySelector('[data-field="filename-template"]')
        .value.trim()
    };

    if (section.hasSavePath) {
      binding.savePath = row.querySelector('[data-field="save-path"]').value.trim();
    }

    if (section.hasOpenAfterSave) {
      binding.openAfterSave = row.querySelector(
        '[data-field="open-after-save"]'
      ).checked;
    }

    return binding;
  });
}

async function refreshAutomationConfig() {
  const [configResponse, statusResponse] = await Promise.all([
    fetch("/api/automation/config"),
    fetch("/api/automation/status")
  ]);

  if (!configResponse.ok) {
    throw new Error("Unable to load automation config.");
  }

  if (!statusResponse.ok) {
    throw new Error("Unable to load automation status.");
  }

  const config = await configResponse.json();
  const status = await statusResponse.json();

  renderBindingSection(bindingSections.save, config.bindings);
  renderBindingSection(bindingSections.direct, config.directBindings);
  renderBindingSection(bindingSections.upload, config.uploadBindings);
  syncBindingSummary();
  automationEnabledInput.checked = Boolean(config.automationEnabled);
  autoStartState.textContent = config.automationEnabled ? "Enabled" : "Disabled";
  renderListenerStatus(status);
  setDirty(false);
}

async function saveAutomationConfig() {
  setAutomationBusyState(true, saveConfigButton, "Saving...", "Save Config");

  try {
    const response = await fetch("/api/automation/config", {
      method: "POST",
      headers: {
        "Content-Type": "application/json"
      },
      body: JSON.stringify({
        bindings: readBindingSection(bindingSections.save),
        directBindings: readBindingSection(bindingSections.direct),
        uploadBindings: readBindingSection(bindingSections.upload),
        automationEnabled: automationEnabledInput.checked
      })
    });

    const payload = await response.json().catch(() => ({}));
    if (!response.ok) {
      throw new Error(payload.error || "Unable to save automation config.");
    }

    await refreshAutomationConfig();
  } catch (error) {
    automationStatus.textContent = error.message;
    listenerBadge.textContent = "Config Error";
    listenerBadge.classList.remove("listener-running");
    listenerBadge.classList.add("listener-stopped");
  } finally {
    setAutomationBusyState(false, saveConfigButton, "Saving...", "Save Config");
  }
}

async function controlAutomation(action, button, pendingLabel, idleLabel) {
  setAutomationBusyState(true, button, pendingLabel, idleLabel);

  try {
    const response = await fetch(`/api/automation/${action}`, {
      method: "POST"
    });
    const payload = await response.json().catch(() => ({}));
    if (!response.ok) {
      throw new Error(payload.error || `Unable to ${action} listener.`);
    }

    renderListenerStatus(payload);
  } catch (error) {
    automationStatus.textContent = error.message;
  } finally {
    setAutomationBusyState(false, button, pendingLabel, idleLabel);
  }
}

renderBindingSection(bindingSections.save, [DEFAULT_SAVE_BINDING]);
renderBindingSection(bindingSections.direct, []);
renderBindingSection(bindingSections.upload, []);
syncBindingSummary();
autoStartState.textContent = automationEnabledInput.checked ? "Enabled" : "Disabled";
refreshAutomationConfig().catch((error) => {
  automationStatus.textContent = error.message;
});
refreshAutomationLogs().catch((error) => {
  const empty = document.createElement("p");
  empty.className = "empty-log";
  empty.textContent = error.message;
  automationLogs.replaceChildren(empty);
});

addSaveBindingButton.addEventListener("click", () => {
  bindingSections.save.container.append(
    createBindingRow(bindingSections.save, {
      hotkey: "",
      filenameTemplate: DEFAULT_SAVE_BINDING.filenameTemplate
    })
  );
  syncBindingSummary();
  setDirty(true);
});

addDirectBindingButton.addEventListener("click", () => {
  bindingSections.direct.container.append(
    createBindingRow(bindingSections.direct, {
      hotkey: "",
      filenameTemplate: DEFAULT_DIRECT_BINDING.filenameTemplate,
      savePath: DEFAULT_DIRECT_BINDING.savePath,
      openAfterSave: DEFAULT_DIRECT_BINDING.openAfterSave
    })
  );
  syncBindingSummary();
  setDirty(true);
});

addUploadBindingButton.addEventListener("click", () => {
  bindingSections.upload.container.append(
    createBindingRow(bindingSections.upload, {
      hotkey: "",
      filenameTemplate: DEFAULT_UPLOAD_BINDING.filenameTemplate
    })
  );
  syncBindingSummary();
  setDirty(true);
});

automationEnabledInput.addEventListener("change", () => {
  autoStartState.textContent = automationEnabledInput.checked
    ? "Enabled"
    : "Disabled";
  setDirty(true);
});

saveConfigButton.addEventListener("click", saveAutomationConfig);
startListenerButton.addEventListener("click", () => {
  controlAutomation("start", startListenerButton, "Starting...", "Start Listener");
});
stopListenerButton.addEventListener("click", () => {
  controlAutomation("stop", stopListenerButton, "Stopping...", "Stop Listener");
});
refreshLogsButton.addEventListener("click", () => {
  refreshAutomationLogs().catch((error) => {
    const empty = document.createElement("p");
    empty.className = "empty-log";
    empty.textContent = error.message;
    automationLogs.replaceChildren(empty);
  });
});

window.setInterval(() => {
  fetch("/api/automation/status")
    .then((response) => response.json())
    .then(renderListenerStatus)
    .catch(() => {});
  refreshAutomationLogs().catch(() => {});
}, 5000);
