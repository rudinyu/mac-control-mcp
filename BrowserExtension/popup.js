const api = globalThis.browser || globalThis.chrome;
const site = document.getElementById("site");
const status = document.getElementById("status");
const button = document.getElementById("grant");
const downloadPermissionButton = document.getElementById("download-permission");
const downloadStatus = document.getElementById("download-status");
const manifest = api.runtime.getManifest();
const isFirefox = Boolean(manifest.browser_specific_settings?.gecko);
let pattern = null;
let origin = null;

function call(owner, method, ...args) {
  if (globalThis.browser) return owner[method](...args);
  return new Promise((resolve, reject) => owner[method](...args, value => {
    const error = api.runtime.lastError;
    if (error) reject(new Error(error.message)); else resolve(value);
  }));
}

function tellBackground(message) {
  call(api.runtime, "sendMessage", message).catch(() => {});
}

(async () => {
  const tabs = await call(api.tabs, "query", { active: true, currentWindow: true });
  const tab = tabs[0];
  try {
    const url = new URL(tab?.url || "");
    if (!["http:", "https:"].includes(url.protocol)) throw new Error("This browser page cannot be authorized.");
    origin = url.origin;
    // A Firefox rule with a port never matches a page. The background page keeps the exact origin.
    pattern = isFirefox ? `${url.protocol}//${url.hostname}/*` : `${url.origin}/*`;
    site.textContent = `Current site: ${url.origin}`;
    if (isFirefox && url.port) {
      site.textContent += `. Firefox asks for all of ${url.hostname}; MacControl uses only port ${url.port}.`;
    }
    button.disabled = false;
  } catch {
    site.textContent = "Open an ordinary HTTP or HTTPS page to grant access.";
  }
})().catch(error => { site.textContent = `Could not read the current tab: ${error.message}`; });

(async () => {
  // The downloads API stays hidden until its permission is granted, so its absence says nothing about support.
  if (!manifest.optional_permissions?.includes("downloads")) {
    downloadPermissionButton.textContent = "Download tracking unavailable";
    downloadStatus.textContent = "This browser does not expose download tracking.";
    return;
  }
  try {
    const granted = await call(api.permissions, "contains", { permissions: ["downloads"] });
    downloadPermissionButton.disabled = granted;
    downloadPermissionButton.textContent = granted ? "Download tracking enabled" : "Enable browser download tracking";
    downloadStatus.textContent = granted
      ? "Downloads use the browser's normal profile and destination."
      : "Optional permission; requested only when you click this button.";
  } catch {
    downloadStatus.textContent = "Could not check the optional downloads permission.";
  }
})();

// Opening the popup is how a person retries a connection that did not start.
(async () => {
  if (!await call(api.permissions, "contains", { permissions: ["nativeMessaging"] })) return;
  const connection = await call(api.runtime, "sendMessage", { kind: "maccontrol-connect" });
  if (!status.textContent && connection?.message) status.textContent = connection.message;
})().catch(() => {});

button.addEventListener("click", async () => {
  button.disabled = true;
  status.textContent = "Waiting for browser permission…";
  try {
    // Do not wait for this: the browser accepts the request below only directly after the click.
    if (isFirefox) tellBackground({ kind: "maccontrol-grant-pending", origin });
    const granted = await call(api.permissions, "request", { permissions: ["nativeMessaging"], origins: [pattern] });
    if (!granted) {
      if (isFirefox) tellBackground({ kind: "maccontrol-grant-pending", origin: null });
      throw new Error("Permission was not granted.");
    }
    const connection = await call(api.runtime, "sendMessage", { kind: "maccontrol-connect", origin });
    if (connection?.connected) status.textContent = "Site permission granted; MacControl connected.";
    else if (connection?.state === "connecting") status.textContent = `Site permission granted. ${connection.message}`;
    else status.textContent = `Site permission granted. ${connection?.message || "MacControl is not connected yet."}`;
  } catch (error) {
    status.textContent = `Setup needs your attention: ${error.message}`;
  } finally {
    button.disabled = false;
  }
});

downloadPermissionButton.addEventListener("click", async () => {
  downloadPermissionButton.disabled = true;
  downloadStatus.textContent = "Waiting for the browser downloads permission…";
  try {
    const granted = await call(api.permissions, "request", { permissions: ["downloads"] });
    if (!granted) throw new Error("The downloads permission was not granted.");
    downloadPermissionButton.textContent = "Download tracking enabled";
    downloadStatus.textContent = "Downloads use the browser's normal profile and destination.";
  } catch (error) {
    downloadPermissionButton.disabled = false;
    downloadStatus.textContent = `Download tracking needs your attention: ${error.message}`;
  }
});
