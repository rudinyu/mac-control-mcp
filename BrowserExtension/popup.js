const api = globalThis.browser || globalThis.chrome;
const site = document.getElementById("site");
const status = document.getElementById("status");
const button = document.getElementById("grant");
const downloadPermissionButton = document.getElementById("download-permission");
const downloadStatus = document.getElementById("download-status");
let pattern = null;

function call(owner, method, ...args) {
  if (globalThis.browser) return owner[method](...args);
  return new Promise((resolve, reject) => owner[method](...args, value => {
    const error = api.runtime.lastError;
    if (error) reject(new Error(error.message)); else resolve(value);
  }));
}

(async () => {
  const tabs = await call(api.tabs, "query", { active: true, currentWindow: true });
  const tab = tabs[0];
  try {
    const url = new URL(tab?.url || "");
    if (!["http:", "https:"].includes(url.protocol)) throw new Error("This browser page cannot be authorized.");
    pattern = `${url.origin}/*`;
    site.textContent = `Current site: ${url.origin}`;
    button.disabled = false;
  } catch {
    site.textContent = "Open an ordinary HTTP or HTTPS page to grant access.";
  }
})().catch(error => { site.textContent = `Could not read the current tab: ${error.message}`; });

(async () => {
  if (!api.downloads?.download || !api.downloads?.search) {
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

button.addEventListener("click", async () => {
  button.disabled = true;
  status.textContent = "Waiting for browser permission…";
  try {
    const granted = await call(api.permissions, "request", { permissions: ["nativeMessaging"], origins: [pattern] });
    if (!granted) throw new Error("Permission was not granted.");
    const connection = await call(api.runtime, "sendMessage", { kind: "maccontrol-connect" });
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
