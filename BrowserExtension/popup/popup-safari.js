const api = globalThis.browser || globalThis.chrome;
const site = document.getElementById("site");
const status = document.getElementById("status");
const button = document.getElementById("grant");
let pattern = null;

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
    await api.runtime.sendMessage({ kind: "maccontrol-connect" });
    status.textContent = "Site permission granted. Safari will poll MacControl while this extension remains enabled.";
  } catch (error) {
    status.textContent = `Setup needs your attention: ${error.message}`;
  } finally {
    button.disabled = false;
  }
});
