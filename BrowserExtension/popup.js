const api = globalThis.browser || globalThis.chrome;
const site = document.getElementById("site");
const status = document.getElementById("status");
const button = document.getElementById("grant");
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
