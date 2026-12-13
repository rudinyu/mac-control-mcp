const api = globalThis.browser || globalThis.chrome;
const site = document.getElementById("site");
const status = document.getElementById("status");
const button = document.getElementById("grant");
const downloadPermissionButton = document.getElementById("download-permission");
const downloadStatus = document.getElementById("download-status");
let pattern = null;

downloadPermissionButton.disabled = true;
downloadPermissionButton.textContent = "Download tracking unsupported in Safari";
downloadStatus.textContent = "This increment supports download tracking in Chrome and Firefox only.";

(async () => {
  const tab = (await api.tabs.query({ active: true, currentWindow: true }))[0];
  try {
    const url = new URL(tab?.url || "");
    if (!["http:", "https:"].includes(url.protocol)) throw new Error("This Safari page cannot be authorized.");
    pattern = `${url.origin}/*`;
    site.textContent = `Current site: ${url.origin}`;
    button.disabled = false;
  } catch {
    site.textContent = "Open an ordinary HTTP or HTTPS page to grant access.";
  }
})().catch(error => { site.textContent = `Could not read the current tab: ${error.message}`; });

button.addEventListener("click", async () => {
  button.disabled = true;
  status.textContent = "Waiting for Safari site permission…";
  try {
    const granted = await api.permissions.request({ origins: [pattern] });
    if (!granted) throw new Error("Safari site permission was not granted.");
    const connection = await api.runtime.sendMessage({ kind: "maccontrol-connect" });
    if (connection?.connected) status.textContent = "Site permission granted; Safari is connected to MacControl.";
    else if (connection?.state === "connecting") status.textContent = `Site permission granted. ${connection.message}`;
    else status.textContent = `Site permission granted. ${connection?.message || "Safari has not connected to MacControl yet."}`;
  } catch (error) {
    status.textContent = `Setup needs your attention: ${error.message}`;
  } finally {
    button.disabled = false;
  }
});
