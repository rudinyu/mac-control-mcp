// Shared by Chrome's service worker and Firefox's background page. MCP can send only the fixed commands below.
(() => {
  const api = globalThis.browser || globalThis.chrome;
  const hostNames = {
    chrome: "com.openai.maccontrol.browser.chrome",
    firefox: "com.openai.maccontrol.browser.firefox",
    safari: "com.openai.maccontrol.browser.safari"
  };
  const browserName = globalThis.MACCONTROL_BROWSER || (globalThis.browser ? "firefox" : "chrome");
  let nativePort = null;
  let reconnectTimer = null;
  let safariPolling = false;

  function call(owner, method, ...args) {
    if (globalThis.browser) return owner[method](...args);
    return new Promise((resolve, reject) => {
      owner[method](...args, value => {
        const error = api.runtime.lastError;
        if (error) reject(new Error(error.message)); else resolve(value);
      });
    });
  }

  function originPattern(rawURL) {
    try {
      const url = new URL(rawURL);
      if (url.protocol !== "https:" && url.protocol !== "http:") return null;
      return `${url.origin}/*`;
    } catch { return null; }
  }

  async function hasSitePermission(url) {
    const pattern = originPattern(url);
    if (!pattern) return false;
    return await call(api.permissions, "contains", { origins: [pattern] });
  }

  function connect() {
    if (browserName === "safari") { ensureConnected(); return true; }
    if (nativePort) return true;
    if (!api.permissions) return false;
    nativePort = api.runtime.connectNative(hostNames[browserName]);
    nativePort.postMessage({ type: "hello", browser: browserName });
    nativePort.onMessage.addListener(message => {
      if (message && message.type === "ready") return;
      handle(message).then(response => nativePort?.postMessage(response)).catch(error => {
        nativePort?.postMessage({ request_id: message?.request_id, ok: false, delivered: false,
          user_action_required: false, message: String(error?.message || error) });
      });
    });
    nativePort.onDisconnect.addListener(() => {
      nativePort = null;
      if (reconnectTimer) clearTimeout(reconnectTimer);
      reconnectTimer = setTimeout(() => { reconnectTimer = null; ensureConnected(); }, 2000);
    });
    return true;
  }

  async function ensureConnected() {
    try {
      if (await call(api.permissions, "contains", { permissions: ["nativeMessaging"] })) {
        if (browserName === "safari") startSafariPoller(); else connect();
      }
      return Boolean(nativePort);
    } catch { return false; }
  }

  async function safariCall(message) {
    return await call(api.runtime, "sendNativeMessage", hostNames.safari, message);
  }

  function startSafariPoller() {
    if (safariPolling || browserName !== "safari") return;
    safariPolling = true;
    (async () => {
      while (safariPolling) {
        try {
          const incoming = await safariCall({ type: "poll" });
          if (incoming?.type === "request" && typeof incoming.request_id === "string") {
            const response = await handle({ ...incoming.payload, request_id: incoming.request_id });
            await safariCall({ type: "response", request_id: incoming.request_id, result: response });
          }
        } catch {
          await new Promise(resolve => setTimeout(resolve, 1500));
        }
      }
    })();
  }

  async function executeAgent(tabID) {
    if (api.scripting && api.scripting.executeScript) {
      await call(api.scripting, "executeScript", { target: { tabId: tabID }, files: ["shared/dom-agent.js"] });
    } else {
      await call(api.tabs, "executeScript", tabID, { file: "shared/dom-agent.js", allFrames: false, runAt: "document_idle" });
    }
  }

  async function pageMessage(tabID, payload) {
    await executeAgent(tabID);
    return await call(api.tabs, "sendMessage", tabID, payload);
  }

  async function handle(request) {
    const requestID = request?.request_id;
    const base = { request_id: requestID, ok: false, user_action_required: false };
    try {
      if (!request || typeof request !== "object") throw new Error("Invalid native request.");
      if (request.command === "tabs") {
        const tabs = await call(api.tabs, "query", {});
        const visible = [];
        let denied = false;
        for (const tab of tabs) {
          if (!Number.isInteger(tab.id)) continue;
          const authorized = await hasSitePermission(tab.url || "");
          if (authorized) visible.push({ tab_id: tab.id, authorized: true, url: tab.url, title: tab.title || "" });
          else {
            denied = true;
            visible.push({ tab_id: tab.id, authorized: false, permission_needed: true });
          }
        }
        return { ...base, ok: true, tabs: visible, user_action_required: denied,
          message: denied ? "Some tabs are listed without page details. Grant per-site access in the browser extension popup." : "Authorized tabs listed." };
      }
      if (!Number.isInteger(request.tab_id) || request.tab_id < 0) throw new Error("tab_id is invalid.");
      const tab = await call(api.tabs, "get", request.tab_id);
      if (!tab || !await hasSitePermission(tab.url || "")) {
        return { ...base, user_action_required: true,
          message: "This site has not been granted to the extension. Open its toolbar popup, grant this site's access, and connect MacControl." };
      }
      if (request.command === "snapshot") {
        const result = await pageMessage(request.tab_id, { command: "snapshot", max_items: request.max_items });
        return { ...base, ...result, ok: true, tab_id: request.tab_id, url: tab.url || "", title: tab.title || "" };
      }
      if (request.command === "action") {
        const result = await pageMessage(request.tab_id, { command: "action", ref: request.ref,
          action: request.action, text: request.text });
        return { ...base, ...result, ok: true, tab_id: request.tab_id, action: request.action };
      }
      throw new Error("Unsupported browser command.");
    } catch (error) {
      return { ...base, message: String(error?.message || error), delivered: false, verified: false };
    }
  }

  api.runtime.onMessage.addListener(message => {
    if (message?.kind === "maccontrol-connect") return ensureConnected();
    if (message?.kind === "maccontrol-status") return Promise.resolve({ connected: Boolean(nativePort) });
    return undefined;
  });
  api.runtime.onStartup?.addListener(() => { ensureConnected(); });
  api.runtime.onInstalled?.addListener(() => { ensureConnected(); });
  globalThis.MacControlBrowser = { connect, ensureConnected };
})();
