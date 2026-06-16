const http = require("node:http");
const { promisify } = require("node:util");
const { execFile, spawn } = require("node:child_process");
const crypto = require("node:crypto");
const fs = require("node:fs/promises");
const path = require("node:path");
const os = require("node:os");
const { pathToFileURL } = require("node:url");

const execFileAsync = promisify(execFile);

const PORT = Number.parseInt(process.env.PORT ?? "3000", 10);
const PUBLIC_DIR = path.join(__dirname, "public");
const MAX_BODY_BYTES = 5 * 1024 * 1024;
const CONFIG_PATH = path.join(__dirname, "automation-config.json");
const HOTKEY_DAEMON_PATH = path.join(__dirname, "automation", "hotkey-daemon.ps1");
const LOG_DIR = path.join(__dirname, "logs");
const AUTOMATION_LOG_PATH = path.join(LOG_DIR, "automation-warnings-errors.jsonl");
const POWERSHELL_PATH =
  "C:\\WINDOWS\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
const LOG_PREVIEW_CHARS = 4096;

const MIME_TYPES = {
  ".css": "text/css; charset=utf-8",
  ".html": "text/html; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml; charset=utf-8"
};

const HOTKEY_MODIFIERS = {
  ALT: 0x0001,
  CTRL: 0x0002,
  CONTROL: 0x0002,
  SHIFT: 0x0004,
  WIN: 0x0008,
  WINDOWS: 0x0008
};

const HOTKEY_KEY_MAP = (() => {
  const keys = {};

  for (let code = 65; code <= 90; code += 1) {
    keys[String.fromCharCode(code)] = code;
  }

  for (let code = 48; code <= 57; code += 1) {
    keys[String.fromCharCode(code)] = code;
  }

  for (let index = 1; index <= 24; index += 1) {
    keys[`F${index}`] = 111 + index;
  }

  return keys;
})();

const DEFAULT_AUTOMATION_CONFIG = {
  bindings: [
    {
      hotkey: "Ctrl+Alt+Shift+P",
      hotkeyBinding: {
        modifiers:
          HOTKEY_MODIFIERS.CTRL |
          HOTKEY_MODIFIERS.ALT |
          HOTKEY_MODIFIERS.SHIFT,
        virtualKey: HOTKEY_KEY_MAP.P
      },
      filenameTemplate: "clipboard-export-{timestamp}"
    }
  ],
  directBindings: [],
  uploadBindings: [],
  automationEnabled: true
};

let automationProcess = null;
let automationStopRequested = false;
const automationStatus = {
  running: false,
  pid: null,
  lastMessage: "Listener has not been started yet.",
  lastError: "",
  hotkeys: DEFAULT_AUTOMATION_CONFIG.bindings.map((binding) => binding.hotkey),
  hotkeySummary: DEFAULT_AUTOMATION_CONFIG.bindings
    .map((binding) => binding.hotkey)
    .join(", ")
};

function sendJson(response, statusCode, payload) {
  response.writeHead(statusCode, {
    "Content-Type": "application/json; charset=utf-8"
  });
  response.end(JSON.stringify(payload));
}

function createTextPreview(value, limit = LOG_PREVIEW_CHARS) {
  if (typeof value !== "string") {
    return null;
  }

  if (value.length <= limit) {
    return value;
  }

  return `${value.slice(0, limit)}...[truncated ${value.length - limit} chars]`;
}

function createSha256(value) {
  if (typeof value !== "string") {
    return null;
  }

  return crypto.createHash("sha256").update(value, "utf8").digest("hex");
}

function serializeError(error) {
  if (!error) {
    return null;
  }

  return {
    name: error.name,
    message: error.message,
    code: error.code,
    statusCode: error.statusCode,
    stack: error.stack
  };
}

function getServerErrorCause(error, fallbackMessage) {
  const message = error?.message || fallbackMessage || "";

  if (message.includes("No Chromium browser was found")) {
    return "The server could not find Chrome or Edge. Set CHROME_PATH if Chromium is installed in a custom location.";
  }

  if (message.includes("HTML input is required")) {
    return "The export request reached the server without usable HTML content.";
  }

  if (message.includes("Target Explorer folder was not found")) {
    return "The folder path sent by the automation listener does not exist or is not a directory.";
  }

  if (error?.statusCode === 400) {
    return "The request data did not pass validation.";
  }

  if (error?.code === "ENOENT") {
    return "A required file or folder path was not found.";
  }

  if (error?.code === "EACCES" || error?.code === "EPERM") {
    return "Windows denied access to a file or folder needed by the operation.";
  }

  if (message.includes("timed out")) {
    return "The Chromium PDF generation process did not finish within the configured timeout.";
  }

  return "A server-side exception occurred while processing the request.";
}

async function appendAutomationDiagnosticLog(entry) {
  await fs.mkdir(LOG_DIR, { recursive: true });
  await fs.appendFile(
    AUTOMATION_LOG_PATH,
    `${JSON.stringify({
      timestamp: new Date().toISOString(),
      source: "server",
      ...entry
    })}\n`,
    "utf8"
  );
}

async function logServerError(error, message, context = {}) {
  console.error(error);

  try {
    await appendAutomationDiagnosticLog({
      level: "error",
      message: error?.message || message,
      cause: getServerErrorCause(error, message),
      error: serializeError(error),
      context
    });
  } catch (logError) {
    console.error(logError);
  }
}

async function logServerWarning(message, cause, context = {}) {
  try {
    await appendAutomationDiagnosticLog({
      level: "warning",
      message,
      cause,
      context
    });
  } catch (logError) {
    console.error(logError);
  }
}

async function readAutomationDiagnosticLogs(limit = 50) {
  let rawLog = "";

  try {
    rawLog = await fs.readFile(AUTOMATION_LOG_PATH, "utf8");
  } catch (error) {
    if (error.code === "ENOENT") {
      return [];
    }

    throw error;
  }

  return rawLog
    .split(/\r?\n/)
    .filter(Boolean)
    .slice(-limit)
    .map((line) => {
      try {
        return JSON.parse(line);
      } catch {
        return {
          timestamp: null,
          source: "server",
          level: "error",
          message: "Unable to parse automation log line.",
          raw: line
        };
      }
    })
    .reverse();
}

function sanitizeFilename(input) {
  const fallback = "export.pdf";
  if (typeof input !== "string" || input.trim() === "") {
    return fallback;
  }

  const cleaned = input
    .trim()
    .replace(/[<>:"/\\|?*\u0000-\u001f]/g, "-")
    .replace(/\s+/g, " ")
    .slice(0, 120);

  if (cleaned === "") {
    return fallback;
  }

  return cleaned.toLowerCase().endsWith(".pdf") ? cleaned : `${cleaned}.pdf`;
}

function createValidationError(message) {
  const error = new Error(message);
  error.statusCode = 400;
  return error;
}

function parseBoolean(value, defaultValue = false) {
  if (typeof value === "boolean") {
    return value;
  }

  return defaultValue;
}

function canonicalizeHotkey(parts, keyToken) {
  const order = ["CTRL", "ALT", "SHIFT", "WIN"];
  const canonicalModifiers = [];

  for (const modifier of order) {
    if (parts.includes(modifier)) {
      canonicalModifiers.push(
        modifier === "CTRL"
          ? "Ctrl"
          : modifier === "ALT"
            ? "Alt"
            : modifier === "SHIFT"
              ? "Shift"
              : "Win"
      );
    }
  }

  canonicalModifiers.push(keyToken);
  return canonicalModifiers.join("+");
}

function parseHotkey(input) {
  if (typeof input !== "string" || input.trim() === "") {
    throw createValidationError("Hotkey is required.");
  }

  const rawParts = input
    .split("+")
    .map((part) => part.trim())
    .filter(Boolean);

  if (rawParts.length < 2) {
    throw createValidationError(
      "Hotkey must include at least one modifier and one key, for example Ctrl+Win+V."
    );
  }

  const normalizedParts = rawParts.map((part) => part.toUpperCase());
  const keyToken = normalizedParts.at(-1);
  const virtualKey = HOTKEY_KEY_MAP[keyToken];

  if (!virtualKey) {
    throw createValidationError(
      "Unsupported hotkey key. Use A-Z, 0-9, or F1-F24 as the final key."
    );
  }

  let modifiers = 0;
  const seenModifiers = new Set();

  for (const token of normalizedParts.slice(0, -1)) {
    const modifierValue = HOTKEY_MODIFIERS[token];

    if (!modifierValue) {
      throw createValidationError(
        "Unsupported hotkey modifier. Use Ctrl, Alt, Shift, and/or Win."
      );
    }

    if (!seenModifiers.has(token)) {
      modifiers |= modifierValue;
      seenModifiers.add(token);
    }
  }

  if (modifiers === 0) {
    throw createValidationError("Hotkey must include at least one modifier.");
  }

  return {
    hotkey: canonicalizeHotkey([...seenModifiers], keyToken),
    hotkeyBinding: {
      modifiers,
      virtualKey
    }
  };
}

function sanitizeFilenameTemplate(input) {
  if (typeof input !== "string" || input.trim() === "") {
    throw createValidationError("Filename template is required.");
  }

  return input.trim().slice(0, 120);
}

function sanitizeSavePath(input) {
  if (typeof input !== "string" || input.trim() === "") {
    throw createValidationError("Save path is required.");
  }

  return path.resolve(input.trim());
}

function getTimestampParts(date = new Date()) {
  const pad = (value) => String(value).padStart(2, "0");
  const year = String(date.getFullYear());
  const month = pad(date.getMonth() + 1);
  const day = pad(date.getDate());
  const hours = pad(date.getHours());
  const minutes = pad(date.getMinutes());
  const seconds = pad(date.getSeconds());

  return {
    date: `${year}-${month}-${day}`,
    time: `${hours}-${minutes}-${seconds}`,
    timestamp: `${year}-${month}-${day}_${hours}-${minutes}-${seconds}`
  };
}

function buildFilenameFromTemplate(template) {
  const values = getTimestampParts();
  const expanded = template
    .replaceAll("{date}", values.date)
    .replaceAll("{time}", values.time)
    .replaceAll("{timestamp}", values.timestamp);

  return sanitizeFilename(expanded);
}

function summarizeHotkeys(bindings) {
  return bindings.map((binding) => binding.hotkey).join(", ");
}

function getAllAutomationBindings(config) {
  return [
    ...(config.bindings ?? []),
    ...(config.directBindings ?? []),
    ...(config.uploadBindings ?? [])
  ];
}

function applyAutomationBindingsToStatus(bindings) {
  automationStatus.hotkeys = bindings.map((binding) => binding.hotkey);
  automationStatus.hotkeySummary = summarizeHotkeys(bindings);
}

function normalizeBindingList(bindings, options) {
  const { idPrefix, required, emptyMessage, extendBinding } = options;

  if (!Array.isArray(bindings)) {
    throw createValidationError("Automation bindings must be an array.");
  }

  if (required && bindings.length === 0) {
    throw createValidationError(emptyMessage);
  }

  return bindings.map((binding, index) => {
    const hotkey = parseHotkey(binding?.hotkey);
    const filenameTemplate = sanitizeFilenameTemplate(binding?.filenameTemplate);

    const normalizedBinding = {
      id: `${idPrefix}-${index + 1}`,
      hotkey: hotkey.hotkey,
      hotkeyBinding: hotkey.hotkeyBinding,
      filenameTemplate
    };

    return typeof extendBinding === "function"
      ? extendBinding(normalizedBinding, binding, index)
      : normalizedBinding;
  });
}

function normalizeAutomationConfig(input) {
  const saveBindings = Array.isArray(input?.bindings)
    ? input.bindings
    : typeof input?.hotkey === "string" || typeof input?.filenameTemplate === "string"
      ? [
          {
            hotkey: input.hotkey ?? DEFAULT_AUTOMATION_CONFIG.bindings[0].hotkey,
            filenameTemplate:
              input.filenameTemplate ??
              DEFAULT_AUTOMATION_CONFIG.bindings[0].filenameTemplate
          }
        ]
      : DEFAULT_AUTOMATION_CONFIG.bindings;

  const bindings = normalizeBindingList(saveBindings, {
    idPrefix: "binding",
    required: false,
    emptyMessage: ""
  });
  const directBindings = normalizeBindingList(input?.directBindings ?? [], {
    idPrefix: "direct-binding",
    required: false,
    emptyMessage: "",
    extendBinding: (normalizedBinding, binding) => ({
      ...normalizedBinding,
      savePath: sanitizeSavePath(binding?.savePath),
      openAfterSave: parseBoolean(binding?.openAfterSave, false)
    })
  });
  const uploadBindings = normalizeBindingList(input?.uploadBindings ?? [], {
    idPrefix: "upload-binding",
    required: false,
    emptyMessage: ""
  });
  const allHotkeys = new Set();
  const allBindings = [...bindings, ...directBindings, ...uploadBindings];

  if (allBindings.length === 0) {
    throw createValidationError("Add at least one hotkey pair.");
  }

  for (const binding of allBindings) {
    if (allHotkeys.has(binding.hotkey)) {
      throw createValidationError(
        `Hotkey ${binding.hotkey} is duplicated. Each configured hotkey must be unique.`
      );
    }

    allHotkeys.add(binding.hotkey);
  }

  return {
    bindings,
    directBindings,
    uploadBindings,
    automationEnabled: parseBoolean(
      input?.automationEnabled,
      DEFAULT_AUTOMATION_CONFIG.automationEnabled
    )
  };
}

async function ensureAutomationDirectory() {
  await fs.mkdir(path.dirname(CONFIG_PATH), { recursive: true });
  await fs.mkdir(path.dirname(HOTKEY_DAEMON_PATH), { recursive: true });
  await fs.mkdir(LOG_DIR, { recursive: true });
}

async function readAutomationConfig() {
  await ensureAutomationDirectory();

  try {
    const rawConfig = await fs.readFile(CONFIG_PATH, "utf8");
    const normalizedConfig = normalizeAutomationConfig(JSON.parse(rawConfig));
    applyAutomationBindingsToStatus(getAllAutomationBindings(normalizedConfig));
    return normalizedConfig;
  } catch (error) {
    if (error.code !== "ENOENT" && error.statusCode !== 400) {
      console.error(error);
    }

    await logServerWarning(
      "Automation config could not be read; default config was written.",
      getServerErrorCause(error, "Unable to read automation config."),
      {
        configPath: CONFIG_PATH,
        error: serializeError(error)
      }
    );

    const defaultConfig = normalizeAutomationConfig(DEFAULT_AUTOMATION_CONFIG);
    await writeAutomationConfig(defaultConfig);
    return defaultConfig;
  }
}

async function writeAutomationConfig(config) {
  const normalizedConfig = normalizeAutomationConfig(config);
  await ensureAutomationDirectory();
  await fs.writeFile(CONFIG_PATH, JSON.stringify(normalizedConfig, null, 2), "utf8");
  applyAutomationBindingsToStatus(getAllAutomationBindings(normalizedConfig));
  return normalizedConfig;
}

function updateAutomationStatus(message, isError = false) {
  automationStatus.lastMessage = message;
  automationStatus.lastError = isError ? message : "";
}

function logAutomationEvent(message, isError = false) {
  const line = `[automation] ${message}`;
  if (isError) {
    console.error(line);
  } else {
    console.log(line);
  }
}

function attachAutomationOutput(stream, isErrorStream) {
  stream.setEncoding("utf8");
  stream.on("data", (chunk) => {
    const lines = chunk
      .split(/\r?\n/)
      .map((line) => line.trim())
      .filter(Boolean);

    for (const line of lines) {
      if (line.startsWith("ready|")) {
        const message = `Listener ready on ${line.slice(6)}.`;
        updateAutomationStatus(message);
        logAutomationEvent(message);
      } else if (line.startsWith("pressed|")) {
        const message = `Hotkey pressed: ${line.slice(8)}.`;
        updateAutomationStatus(message);
        logAutomationEvent(message);
      } else if (line.startsWith("saved|")) {
        const message = `Saved PDF to ${line.slice(6)}.`;
        updateAutomationStatus(message);
        logAutomationEvent(message);
      } else if (line.startsWith("uploaded|")) {
        const message = `Uploaded PDF from ${line.slice(9)}.`;
        updateAutomationStatus(message);
        logAutomationEvent(message);
      } else if (line.startsWith("warning|")) {
        const message = line.slice(8);
        updateAutomationStatus(message, true);
        logAutomationEvent(message, true);
      } else if (line.startsWith("error|")) {
        const message = line.slice(6);
        updateAutomationStatus(message, true);
        logAutomationEvent(message, true);
      } else if (isErrorStream) {
        updateAutomationStatus(line, true);
        logAutomationEvent(line, true);
        void appendAutomationDiagnosticLog({
          level: "error",
          message: line,
          cause: "The PowerShell automation listener wrote to stderr before a structured status line was available.",
          context: {
            stream: "stderr",
            daemonPath: HOTKEY_DAEMON_PATH
          }
        }).catch((error) => console.error(error));
      } else {
        updateAutomationStatus(line);
        logAutomationEvent(line);
      }
    }
  });
}

async function startAutomationDaemon(options = {}) {
  const { honorAutoStart = false } = options;
  const config = await readAutomationConfig();

  if (honorAutoStart && !config.automationEnabled) {
    automationStatus.running = false;
    automationStatus.pid = null;
    updateAutomationStatus("Listener is disabled in automation settings.");
    return automationStatus;
  }

  if (automationProcess && automationStatus.running) {
    return automationStatus;
  }

  automationStopRequested = false;

  const child = spawn(
    POWERSHELL_PATH,
    [
      "-NoProfile",
      "-ExecutionPolicy",
      "Bypass",
      "-STA",
      "-File",
      HOTKEY_DAEMON_PATH,
      "-ConfigPath",
      CONFIG_PATH,
      "-ServerBaseUrl",
      `http://127.0.0.1:${PORT}`
    ],
    {
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"]
    }
  );

  automationProcess = child;
  automationStatus.running = true;
  automationStatus.pid = child.pid ?? null;
  const allBindings = getAllAutomationBindings(config);
  applyAutomationBindingsToStatus(allBindings);
  updateAutomationStatus(`Starting listener for ${summarizeHotkeys(allBindings)}...`);

  attachAutomationOutput(child.stdout, false);
  attachAutomationOutput(child.stderr, true);

  child.on("error", (error) => {
    automationStatus.running = false;
    automationStatus.pid = null;
    automationProcess = null;
    updateAutomationStatus(`Failed to start listener: ${error.message}`, true);
    void appendAutomationDiagnosticLog({
      level: "error",
      message: `Failed to start listener: ${error.message}`,
      cause: getServerErrorCause(error, "Failed to start listener."),
      error: serializeError(error),
      context: {
        daemonPath: HOTKEY_DAEMON_PATH,
        powershellPath: POWERSHELL_PATH
      }
    }).catch((logError) => console.error(logError));
  });

  child.on("exit", (code) => {
    automationStatus.running = false;
    automationStatus.pid = null;
    automationProcess = null;

    if (automationStopRequested) {
      updateAutomationStatus("Listener stopped.");
      automationStopRequested = false;
      return;
    }

    updateAutomationStatus(
      `Listener exited unexpectedly with code ${code ?? "unknown"}.`,
      true
    );
    void appendAutomationDiagnosticLog({
      level: "error",
      message: `Listener exited unexpectedly with code ${code ?? "unknown"}.`,
      cause: "The PowerShell automation listener process stopped without a requested shutdown.",
      context: {
        exitCode: code,
        daemonPath: HOTKEY_DAEMON_PATH
      }
    }).catch((error) => console.error(error));
  });

  return automationStatus;
}

async function stopAutomationDaemon() {
  if (!automationProcess) {
    automationStatus.running = false;
    automationStatus.pid = null;
    updateAutomationStatus("Listener is not running.");
    return automationStatus;
  }

  automationStopRequested = true;
  updateAutomationStatus("Stopping listener...");

  const processToStop = automationProcess;
  processToStop.kill();

  await new Promise((resolve) => {
    const timeoutId = setTimeout(resolve, 1500);
    processToStop.once("exit", () => {
      clearTimeout(timeoutId);
      resolve();
    });
  });

  return automationStatus;
}

async function restartAutomationDaemon(options = {}) {
  await stopAutomationDaemon();
  await new Promise((resolve) => setTimeout(resolve, 250));
  return startAutomationDaemon(options);
}

async function readJsonBody(request) {
  const chunks = [];
  let totalBytes = 0;

  for await (const chunk of request) {
    totalBytes += chunk.length;
    if (totalBytes > MAX_BODY_BYTES) {
      const error = new Error("Request body exceeds 5 MB.");
      error.statusCode = 413;
      throw error;
    }
    chunks.push(chunk);
  }

  const body = Buffer.concat(chunks).toString("utf8");

  try {
    return JSON.parse(body);
  } catch {
    const error = new Error("Invalid JSON body.");
    error.statusCode = 400;
    throw error;
  }
}

async function resolveChromePath() {
  const candidates = [
    process.env.CHROME_PATH,
    "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
    "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
    "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
    "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe"
  ].filter(Boolean);

  for (const candidate of candidates) {
    try {
      await fs.access(candidate);
      return candidate;
    } catch {
      // Try the next known Chromium path.
    }
  }

  throw new Error(
    "No Chromium browser was found. Set CHROME_PATH to chrome.exe or msedge.exe."
  );
}

async function exportPdfFromHtml(html) {
  if (typeof html !== "string" || html.trim() === "") {
    const error = new Error("HTML input is required.");
    error.statusCode = 400;
    throw error;
  }

  const chromePath = await resolveChromePath();
  const tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "chromium-pdf-"));
  const profileDir = path.join(tempDir, "profile");
  const htmlPath = path.join(tempDir, "document.html");
  const pdfPath = path.join(tempDir, "document.pdf");

  try {
    await fs.mkdir(profileDir, { recursive: true });
    await fs.writeFile(htmlPath, html, "utf8");

    const htmlUrl = pathToFileURL(htmlPath).href;

    const args = [
      "--headless=new",
      "--disable-gpu",
      "--hide-scrollbars",
      "--allow-file-access-from-files",
      "--run-all-compositor-stages-before-draw",
      "--virtual-time-budget=5000",
      "--no-pdf-header-footer",
      `--user-data-dir=${profileDir}`,
      `--print-to-pdf=${pdfPath}`,
      htmlUrl
    ];

    await execFileAsync(chromePath, args, {
      windowsHide: true,
      timeout: 45000,
      maxBuffer: 10 * 1024 * 1024
    });

    return {
      pdfBuffer: await fs.readFile(pdfPath),
      cleanup: async () => {
        await fs.rm(tempDir, { recursive: true, force: true });
      }
    };
  } catch (error) {
    await fs.rm(tempDir, { recursive: true, force: true });
    throw error;
  }
}

async function resolveTargetFolder(input) {
  if (typeof input !== "string" || input.trim() === "") {
    throw createValidationError("Folder path is required.");
  }

  const folderPath = path.resolve(input.trim());
  const stats = await fs.stat(folderPath).catch(() => null);

  if (!stats || !stats.isDirectory()) {
    throw createValidationError("Target Explorer folder was not found.");
  }

  return folderPath;
}

async function savePdfToFolder(html, folderPath, filenameTemplate) {
  const config = await readAutomationConfig();
  const resolvedFolderPath = await resolveTargetFolder(folderPath);
  const template =
    typeof filenameTemplate === "string" && filenameTemplate.trim() !== ""
      ? sanitizeFilenameTemplate(filenameTemplate)
      : config.bindings[0].filenameTemplate;
  const filename = buildFilenameFromTemplate(template);
  const outputPath = path.join(resolvedFolderPath, filename);
  const { pdfBuffer, cleanup } = await exportPdfFromHtml(html);

  try {
    await fs.writeFile(outputPath, pdfBuffer);
    return outputPath;
  } finally {
    await cleanup();
  }
}

async function serveStaticFile(requestPath, response) {
  const normalizedPath = requestPath === "/" ? "/index.html" : requestPath;
  const targetPath = path.join(PUBLIC_DIR, normalizedPath);
  const relativeTarget = path.relative(PUBLIC_DIR, targetPath);

  if (relativeTarget.startsWith("..") || path.isAbsolute(relativeTarget)) {
    sendJson(response, 403, { error: "Forbidden." });
    return;
  }

  try {
    const fileBuffer = await fs.readFile(targetPath);
    const extension = path.extname(targetPath);
    response.writeHead(200, {
      "Content-Type": MIME_TYPES[extension] ?? "application/octet-stream",
      "Cache-Control": "no-store"
    });
    response.end(fileBuffer);
  } catch (error) {
    if (error.code === "ENOENT") {
      sendJson(response, 404, { error: "Not found." });
      return;
    }

    await logServerError(error, "Unable to read the requested file.", {
      route: "static",
      requestPath,
      targetPath
    });
    sendJson(response, 500, { error: "Unable to read the requested file." });
  }
}

const server = http.createServer(async (request, response) => {
  const requestUrl = new URL(request.url, `http://${request.headers.host ?? "localhost"}`);

  if (request.method === "GET" && requestUrl.pathname === "/api/automation/config") {
    try {
      sendJson(response, 200, await readAutomationConfig());
    } catch (error) {
      await logServerError(error, "Unable to read automation config.", {
        method: request.method,
        route: requestUrl.pathname
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "Unable to read automation config."
      });
    }
    return;
  }

  if (request.method === "GET" && requestUrl.pathname === "/api/automation/logs") {
    try {
      const requestedLimit = Number.parseInt(
        requestUrl.searchParams.get("limit") ?? "50",
        10
      );
      const limit = Number.isFinite(requestedLimit)
        ? Math.min(Math.max(requestedLimit, 1), 200)
        : 50;
      sendJson(response, 200, {
        path: AUTOMATION_LOG_PATH,
        entries: await readAutomationDiagnosticLogs(limit)
      });
    } catch (error) {
      await logServerError(error, "Unable to read automation logs.", {
        method: request.method,
        route: requestUrl.pathname
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "Unable to read automation logs."
      });
    }
    return;
  }

  if (request.method === "GET" && requestUrl.pathname === "/api/automation/status") {
    sendJson(response, 200, automationStatus);
    return;
  }

  if (request.method === "POST" && requestUrl.pathname === "/api/automation/config") {
    let body = null;
    try {
      body = await readJsonBody(request);
      const config = await writeAutomationConfig(body);

      if (automationProcess) {
        await restartAutomationDaemon();
      } else if (config.automationEnabled) {
        await startAutomationDaemon({ honorAutoStart: true });
      } else {
        await stopAutomationDaemon();
      }

      sendJson(response, 200, config);
    } catch (error) {
      await logServerError(error, "Unable to save automation config.", {
        method: request.method,
        route: requestUrl.pathname,
        configKeys: body && typeof body === "object" ? Object.keys(body) : []
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "Unable to save automation config."
      });
    }
    return;
  }

  if (request.method === "POST" && requestUrl.pathname === "/api/automation/start") {
    try {
      sendJson(response, 200, await startAutomationDaemon());
    } catch (error) {
      await logServerError(error, "Unable to start listener.", {
        method: request.method,
        route: requestUrl.pathname
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "Unable to start listener."
      });
    }
    return;
  }

  if (request.method === "POST" && requestUrl.pathname === "/api/automation/stop") {
    try {
      sendJson(response, 200, await stopAutomationDaemon());
    } catch (error) {
      await logServerError(error, "Unable to stop listener.", {
        method: request.method,
        route: requestUrl.pathname
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "Unable to stop listener."
      });
    }
    return;
  }

  if (
    request.method === "POST" &&
    requestUrl.pathname === "/api/automation/clipboard-export"
  ) {
    let body = null;
    let html = "";
    let folderPath = "";
    let filenameTemplate = "";

    try {
      body = await readJsonBody(request);
      html = typeof body.html === "string" ? body.html : "";
      folderPath = typeof body.folderPath === "string" ? body.folderPath : "";
      filenameTemplate =
        typeof body.filenameTemplate === "string" ? body.filenameTemplate : "";
      const outputPath = await savePdfToFolder(html, folderPath, filenameTemplate);
      sendJson(response, 200, { path: outputPath });
    } catch (error) {
      await logServerError(error, "Clipboard export failed.", {
        method: request.method,
        route: requestUrl.pathname,
        folderPath,
        filenameTemplate,
        clipboardHtmlLength: html.length,
        clipboardHtmlSha256: createSha256(html),
        clipboardHtmlPreview: createTextPreview(html),
        bodyKeys: body && typeof body === "object" ? Object.keys(body) : []
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "Clipboard export failed."
      });
    }
    return;
  }

  if (request.method === "POST" && requestUrl.pathname === "/api/export") {
    let body = null;
    let html = "";
    let filename = "";

    try {
      body = await readJsonBody(request);
      html = typeof body.html === "string" ? body.html : "";
      filename = sanitizeFilename(body.filename);
      const { pdfBuffer, cleanup } = await exportPdfFromHtml(html);

      response.writeHead(200, {
        "Content-Type": "application/pdf",
        "Content-Disposition": `attachment; filename="${filename}"`,
        "Cache-Control": "no-store"
      });
      response.end(pdfBuffer, async () => {
        await cleanup();
      });
    } catch (error) {
      await logServerError(error, "PDF export failed.", {
        method: request.method,
        route: requestUrl.pathname,
        filename,
        htmlLength: html.length,
        htmlSha256: createSha256(html),
        htmlPreview: createTextPreview(html),
        bodyKeys: body && typeof body === "object" ? Object.keys(body) : []
      });
      sendJson(response, error.statusCode ?? 500, {
        error: error.message || "PDF export failed."
      });
    }
    return;
  }

  if (request.method === "GET") {
    await serveStaticFile(requestUrl.pathname, response);
    return;
  }

  sendJson(response, 405, { error: "Method not allowed." });
});

server.listen(PORT, () => {
  console.log(`Chromium HTML-to-PDF tool running at http://localhost:${PORT}`);
  readAutomationConfig()
    .then((config) => {
      applyAutomationBindingsToStatus(getAllAutomationBindings(config));
      if (config.automationEnabled) {
        return startAutomationDaemon({ honorAutoStart: true });
      }
      updateAutomationStatus("Listener is disabled in automation settings.");
      return null;
    })
    .catch((error) => {
      console.error(error);
      updateAutomationStatus(
        error.message || "Unable to initialize automation settings.",
        true
      );
      void appendAutomationDiagnosticLog({
        level: "error",
        message: error.message || "Unable to initialize automation settings.",
        cause: getServerErrorCause(error, "Unable to initialize automation settings."),
        error: serializeError(error),
        context: {
          operation: "server startup",
          configPath: CONFIG_PATH
        }
      }).catch((logError) => console.error(logError));
    });
});
