// Shared by Chrome's service worker and Firefox's background page. MCP can send only the fixed commands below.
(() => {
  const api = globalThis.browser || globalThis.chrome;
  const hostNames = {
    chrome: "com.openai.maccontrol.browser.chrome",
    firefox: "com.openai.maccontrol.browser.firefox",
    safari: "com.openai.maccontrol.browser.safari"
  };
  const browserName = globalThis.MACCONTROL_BROWSER || (globalThis.browser ? "firefox" : "chrome");
  const downloadEntriesKey = "maccontrolDownloadRefsV1";
  const maximumDownloadRefs = 32;
  const downloadRefLifetimeMs = 30 * 60 * 1000;
  const downloadDestinationLabel = "browser_default_downloads";
  const downloadAPIMissingMessage = "Download tracking is allowed, but the browser has not made it available to the extension yet. Turn the extension off and on, then retry.";
  const grantedOriginsKey = "maccontrolGrantedOriginsV1";
  const maximumGrantedOrigins = 200;
  const pendingGrantLifetimeMs = 5 * 60 * 1000;
  let pendingGrant = null;
  let memoryDownloadEntries = [];
  let nativePort = null;
  let nativeReady = false;
  let connectionState = "disconnected";
  let connectionMessage = "MacControl is not connected.";
  let connectingPromise = null;
  let reconnectTimer = null;
  let safariPolling = false;
  const snapshotReadMessage = "Page snapshot read.";
  const otherProfileMessage = "Another profile of this browser is connected to MacControl. Close that profile or turn its extension off, then reopen this popup.";

  function setStatus(state, message) {
    connectionState = state;
    connectionMessage = message;
    return status();
  }

  function status() {
    return { state: connectionState, connected: connectionState === "connected", message: connectionMessage };
  }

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
      // A Firefox rule with a port never matches a page, so Firefox grants a host with all its ports.
      return browserName === "firefox" ? `${url.protocol}//${url.hostname}/*` : `${url.origin}/*`;
    } catch { return null; }
  }

  function pageOrigin(rawURL) {
    try {
      const url = new URL(rawURL);
      if (url.protocol !== "https:" && url.protocol !== "http:") return null;
      return url.origin;
    } catch { return null; }
  }

  function pageURL(rawURL) {
    try {
      const url = new URL(rawURL);
      if (url.protocol !== "https:" && url.protocol !== "http:") return null;
      return url.href;
    } catch { return null; }
  }

  function navigationURL(rawURL) {
    try {
      if (typeof rawURL !== "string" || rawURL.length === 0 || [...rawURL].length > 4096 ||
          rawURL !== rawURL.trim() || /[\u0000-\u0020\u007f]/.test(rawURL) ||
          !/^https?:\/\//i.test(rawURL)) return null;
      const authority = rawURL.slice(rawURL.indexOf("://") + 3).split(/[/?#]/, 1)[0];
      if (authority.includes("@")) return null;
      const url = new URL(rawURL);
      if ((url.protocol !== "https:" && url.protocol !== "http:") || !url.hostname ||
          url.username !== "" || url.password !== "") return null;
      return url.href;
    } catch { return null; }
  }

  function downloadTrackingSupported() {
    return browserName !== "safari";
  }

  // Browsers hide this API until the optional downloads permission is granted.
  function downloadAPIReady() {
    return typeof api.downloads?.download === "function" && typeof api.downloads?.search === "function";
  }

  async function downloadPermissionGranted() {
    if (!api.permissions) return false;
    return await call(api.permissions, "contains", { permissions: ["downloads"] }) === true;
  }

  function isDownloadRef(value) {
    return typeof value === "string" && /^bcd-[0-9a-f]{48}$/.test(value);
  }

  function validDownloadEntry(entry) {
    return !!entry && typeof entry === "object" && isDownloadRef(entry.ref) &&
      Number.isSafeInteger(entry.download_id) && entry.download_id >= 0 &&
      Number.isInteger(entry.tab_id) && entry.tab_id >= 0 &&
      typeof entry.source_origin === "string" && pageOrigin(entry.source_origin) === entry.source_origin &&
      typeof entry.destination_origin === "string" && pageOrigin(entry.destination_origin) === entry.destination_origin &&
      Number.isSafeInteger(entry.created_at) && entry.created_at >= 0;
  }

  async function readDownloadEntries() {
    if (browserName === "chrome") {
      const session = api.storage?.session;
      if (!session || typeof session.get !== "function" || typeof session.set !== "function") {
        throw new Error("Chrome session storage is unavailable.");
      }
      const stored = await call(session, "get", downloadEntriesKey);
      if (stored?.[downloadEntriesKey] === undefined) return [];
      if (!Array.isArray(stored[downloadEntriesKey])) throw new Error("Stored download references are invalid.");
      return stored[downloadEntriesKey];
    }
    return memoryDownloadEntries.slice();
  }

  async function writeDownloadEntries(entries) {
    if (browserName === "chrome") {
      await call(api.storage.session, "set", { [downloadEntriesKey]: entries });
    } else {
      memoryDownloadEntries = entries.slice();
    }
  }

  function opaqueDownloadRef(entries) {
    if (!globalThis.crypto?.getRandomValues || typeof Uint8Array !== "function") {
      throw new Error("Secure random values are unavailable.");
    }
    for (let attempt = 0; attempt < 4; attempt += 1) {
      const bytes = new Uint8Array(24);
      globalThis.crypto.getRandomValues(bytes);
      const ref = `bcd-${Array.from(bytes, value => value.toString(16).padStart(2, "0")).join("")}`;
      if (!entries.some(entry => entry?.ref === ref)) return ref;
    }
    throw new Error("Could not create a unique download reference.");
  }

  function downloadStartResult(base, request, status, message, options = {}) {
    return { ...base, tab_id: request.tab_id, download_ref: options.downloadRef ?? null, status,
      bytes_received: null, file_size: null, destination: downloadDestinationLabel,
      delivered: Object.prototype.hasOwnProperty.call(options, "delivered") ? options.delivered : false, outcome_unknown: options.outcomeUnknown ?? false,
      user_action_required: options.userActionRequired ?? false, message };
  }

  function downloadStatusResult(base, request, status, message, options = {}) {
    return { ...base, tab_id: request.tab_id, download_ref: isDownloadRef(request.download_ref) ? request.download_ref : null, status,
      bytes_received: options.bytesReceived ?? null, file_size: options.fileSize ?? null,
      destination: downloadDestinationLabel, user_action_required: options.userActionRequired ?? false, message };
  }

  async function startDownload(request, base, initialTab, isWanted) {
    if (!downloadTrackingSupported()) {
      return downloadStartResult(base, request, "unsupported", "Download tracking is unsupported by this browser extension.");
    }
    const destination = navigationURL(request.url);
    if (!destination) {
      return downloadStartResult(base, request, "invalid", "url must be an absolute HTTP(S) URL without credentials, whitespace, or control characters.");
    }
    const sourceOrigin = pageOrigin(initialTab?.url || "");
    const destinationOrigin = pageOrigin(destination);
    if (!sourceOrigin || !destinationOrigin) {
      return downloadStartResult(base, request, "permission_required", "The current page and destination must be authorized HTTP(S) origins.", { userActionRequired: true });
    }

    let entries;
    try {
      if (!await downloadPermissionGranted()) {
        return downloadStartResult(base, request, "permission_required", "Enable download tracking from the browser extension popup before starting a download.", { userActionRequired: true });
      }
      if (!downloadAPIReady()) {
        return downloadStartResult(base, request, "unavailable", `${downloadAPIMissingMessage} No download was started.`, { userActionRequired: true });
      }
      const storedEntries = await readDownloadEntries();
      const now = Date.now();
      entries = storedEntries.filter(entry => validDownloadEntry(entry) && now >= entry.created_at &&
        now - entry.created_at < downloadRefLifetimeMs);
      if (entries.length !== storedEntries.length) await writeDownloadEntries(entries);
    } catch {
      return downloadStartResult(base, request, "unavailable", "The session-only download tracker is unavailable; no download was started.", { userActionRequired: true });
    }
    if (entries.length >= maximumDownloadRefs) {
      return downloadStartResult(base, request, "limit_reached", "The session tracker already holds 32 active references. Wait for one to expire before starting another tracked download.");
    }

    let ref;
    try { ref = opaqueDownloadRef(entries); }
    catch {
      return downloadStartResult(base, request, "unavailable", "A secure download reference could not be created; no download was started.", { userActionRequired: true });
    }

    // Recheck the exact tab and both site grants after storage work, immediately before dispatch.
    let currentTab;
    let permissionsStillValid = false;
    let downloadsStillGranted = false;
    try {
      currentTab = await call(api.tabs, "get", request.tab_id);
      const currentOrigin = pageOrigin(currentTab?.url || "");
      permissionsStillValid = !!currentTab && currentOrigin === sourceOrigin &&
        await hasSitePermission(currentTab.url || "") && await hasSitePermission(destination);
      downloadsStillGranted = await downloadPermissionGranted();
    } catch { /* fail closed below */ }
    if (!permissionsStillValid || !downloadsStillGranted) {
      return downloadStartResult(base, request, "permission_required", "The current tab, site grant, or optional downloads permission changed before dispatch. Recheck permissions and retry.", { userActionRequired: true });
    }

    requireWanted(isWanted);
    let downloadID;
    try {
      // Supply only the URL. Browser defaults control cookies, destination, filename conflicts, and save dialogs.
      downloadID = await call(api.downloads, "download", { url: destination });
      if (!Number.isInteger(downloadID) || downloadID < 0) throw new Error("The browser returned no download ID.");
    } catch {
      return downloadStartResult(base, request, "unknown", "The download may have started but its response was lost. Check the browser download manager before deciding whether to retry.", { downloadRef: null, delivered: null, outcomeUnknown: true, userActionRequired: true });
    }

    const entry = { ref, download_id: downloadID, tab_id: request.tab_id, source_origin: sourceOrigin,
      destination_origin: destinationOrigin, created_at: Date.now() };
    try {
      await writeDownloadEntries([...entries, entry]);
    } catch {
      return downloadStartResult(base, request, "unknown", "The browser accepted the download, but its session reference could not be saved. Check the browser download manager before deciding whether to retry.", { downloadRef: null, delivered: null, outcomeUnknown: true, userActionRequired: true });
    }
    return downloadStartResult(base, request, "started", "The browser accepted this download. It uses the browser profile's normal cookies and default downloads destination; use the returned reference to check status.", { downloadRef: ref, delivered: true });
  }

  async function readDownloadStatus(request, base) {
    if (!downloadTrackingSupported()) {
      return downloadStatusResult(base, request, "unsupported", "Download tracking is unsupported by this browser extension.");
    }
    if (!isDownloadRef(request.download_ref)) {
      return downloadStatusResult(base, request, "unknown", "The download reference is invalid, unknown, or expired.");
    }
    let entries;
    try { entries = await readDownloadEntries(); }
    catch {
      return downloadStatusResult(base, request, "unavailable", "The session-only download tracker is unavailable.", { userActionRequired: true });
    }
    const entry = entries.find(candidate => candidate?.ref === request.download_ref);
    if (!validDownloadEntry(entry) || entry.tab_id !== request.tab_id || Date.now() < entry.created_at ||
        Date.now() - entry.created_at >= downloadRefLifetimeMs) {
      return downloadStatusResult(base, request, "unknown", "The download reference is unknown, expired, or belongs to a different tab.");
    }

    let authorized = false;
    let downloadsGranted = false;
    try {
      const currentTab = await call(api.tabs, "get", request.tab_id);
      authorized = !!currentTab && !!pageOrigin(currentTab.url || "") &&
        await hasSitePermission(currentTab.url || "") && await hasSitePermission(entry.source_origin) &&
        await hasSitePermission(entry.destination_origin);
      downloadsGranted = await downloadPermissionGranted();
    } catch { /* fail closed below */ }
    if (!authorized || !downloadsGranted) {
      return downloadStatusResult(base, request, "permission_required", "The original site or optional downloads permission is no longer granted.", { userActionRequired: true });
    }

    if (!downloadAPIReady()) {
      return downloadStatusResult(base, request, "unavailable", downloadAPIMissingMessage, { userActionRequired: true });
    }

    let items;
    try { items = await call(api.downloads, "search", { id: entry.download_id }); }
    catch {
      return downloadStatusResult(base, request, "unavailable", "The browser could not read this download's status.", { userActionRequired: true });
    }
    const item = Array.isArray(items) ? items.find(candidate => candidate?.id === entry.download_id) : null;
    if (!item) return downloadStatusResult(base, request, "unknown", "The browser no longer has status for this reference. Check its download manager.");

    let status = "unknown";
    if (item.state === "in_progress") status = "in_progress";
    else if (item.state === "complete") status = "complete";
    else if (item.state === "interrupted" && item.error === "USER_CANCELED") status = "cancelled";
    else if (item.state === "interrupted") status = "interrupted";
    const bytesReceived = Number.isSafeInteger(item.bytesReceived) && item.bytesReceived >= 0 ? item.bytesReceived : null;
    const fileSize = Number.isSafeInteger(item.fileSize) && item.fileSize >= 0 ? item.fileSize : null;
    return downloadStatusResult(base, request, status, "Download status read from the browser. No file contents or local file details are returned.",
      { bytesReceived, fileSize });
  }

  function redactURL(rawURL) {
    try {
      const url = new URL(rawURL);
      url.search = "";
      url.hash = "";
      return url.href;
    } catch { return ""; }
  }

  async function hasSitePermission(url) {
    const pattern = originPattern(url);
    if (!pattern) return false;
    if (await call(api.permissions, "contains", { origins: [pattern] }) !== true) return false;
    // Firefox's own grant covers every port of the host. Use only the exact origins the user chose in the popup.
    return browserName !== "firefox" || (await readGrantedOrigins()).includes(pageOrigin(url));
  }

  async function readGrantedOrigins() {
    const stored = await call(api.storage.local, "get", grantedOriginsKey);
    const origins = stored?.[grantedOriginsKey];
    return Array.isArray(origins) ? origins.filter(origin => typeof origin === "string") : [];
  }

  async function rememberGrantedOrigin(origin) {
    const pattern = originPattern(origin);
    if (!pattern || pageOrigin(origin) !== origin) return;
    if (await call(api.permissions, "contains", { origins: [pattern] }) !== true) return;
    const others = (await readGrantedOrigins()).filter(candidate => candidate !== origin);
    await call(api.storage.local, "set", { [grantedOriginsKey]: [...others, origin].slice(-maximumGrantedOrigins) });
  }

  // Chrome gives connectNative only to scripts that start after the grant, so a running background script must restart.
  // Only a grant or the popup gets here, so a browser that never offers it cannot cause a loop.
  async function connectAfterGrant() {
    if (browserName !== "safari" && typeof api.runtime.connectNative !== "function" &&
        typeof api.runtime.reload === "function" &&
        await call(api.permissions, "contains", { permissions: ["nativeMessaging"] })) {
      api.runtime.reload();
      return setStatus("connecting", "The extension is restarting to connect to MacControl.");
    }
    return await ensureConnected();
  }

  // The browser's permission prompt can close the popup before it hears the answer, so finish its work here.
  async function permissionsAdded(added) {
    const pending = pendingGrant;
    if (browserName === "firefox" && pending && Date.now() - pending.at < pendingGrantLifetimeMs &&
        added?.origins?.includes(originPattern(pending.origin))) {
      pendingGrant = null;
      await rememberGrantedOrigin(pending.origin);
    }
    return await connectAfterGrant();
  }

  function fromPopup(sender) {
    return typeof sender?.url === "string" && typeof api.runtime.getURL === "function" &&
      sender.url.split(/[?#]/, 1)[0] === api.runtime.getURL("popup/popup.html");
  }

  async function popupConnect(message, sender) {
    if (browserName === "firefox" && typeof message.origin === "string" && fromPopup(sender)) {
      pendingGrant = null;
      await rememberGrantedOrigin(message.origin);
    }
    return await connectAfterGrant();
  }

  function scheduleReconnect(delayMs) {
    if (reconnectTimer) clearTimeout(reconnectTimer);
    reconnectTimer = setTimeout(() => { reconnectTimer = null; ensureConnected(); }, delayMs);
  }

  function connect() {
    if (browserName === "safari") return ensureConnected();
    if (nativeReady) return Promise.resolve(status());
    if (connectingPromise) return connectingPromise;
    if (!api.permissions) return Promise.resolve(setStatus("disconnected", "Browser permissions are unavailable."));
    setStatus("connecting", "Waiting for the MacControl native host handshake.");
    try {
      const port = api.runtime.connectNative(hostNames[browserName]);
      nativePort = port;
      nativeReady = false;
      connectingPromise = new Promise(resolve => {
        let settled = false;
        let refused = false;
        const finish = (state, message) => {
          if (settled) return;
          settled = true;
          clearTimeout(handshakeTimer);
          resolve(setStatus(state, message));
        };
        const handshakeTimer = setTimeout(() => {
          if (nativePort === port && !nativeReady) {
            nativePort = null;
            finish("disconnected", "MacControl did not complete the native host handshake. Start MacControl and retry.");
            port.disconnect();
            // Browsers do not report a disconnect to the side that asked for it.
            scheduleReconnect(2000);
          }
        }, 5000);
        port.onMessage.addListener(message => {
          if (nativePort !== port) return;
          if (!nativeReady) {
            if (message?.type === "ready" && message.browser === browserName) {
              nativeReady = true;
              finish("connected", "MacControl is connected.");
            } else if (message?.type === "refused" && message.browser === browserName) {
              refused = true;
              finish("disconnected", otherProfileMessage);
            }
            return;
          }
          handle(message, () => nativePort === port && nativeReady).then(response => {
            if (nativePort === port && nativeReady) port.postMessage(response);
          }).catch(error => {
            if (nativePort === port && nativeReady) port.postMessage({ request_id: message?.request_id,
              ok: false, delivered: false, user_action_required: false, message: String(error?.message || error) });
          });
        });
        port.onDisconnect.addListener(() => {
          const detail = api.runtime.lastError?.message;
          if (nativePort === port) {
            nativePort = null;
            nativeReady = false;
            setStatus("disconnected", refused ? otherProfileMessage :
              detail ? `MacControl disconnected: ${detail}` : "MacControl disconnected.");
            scheduleReconnect(refused ? 30000 : 2000);
          }
          finish("disconnected", detail ? `MacControl native host handshake failed: ${detail}` :
            "MacControl disconnected before completing the native host handshake.");
        });
        try { port.postMessage({ type: "hello", browser: browserName }); }
        catch (error) { finish("disconnected", `Could not start the MacControl handshake: ${String(error?.message || error)}`); }
      }).finally(() => { connectingPromise = null; });
      return connectingPromise;
    } catch (error) {
      nativePort = null;
      nativeReady = false;
      connectingPromise = null;
      return Promise.resolve(setStatus("disconnected", `Could not connect to the MacControl native host: ${String(error?.message || error)}`));
    }
  }

  async function ensureConnected() {
    try {
      if (!await call(api.permissions, "contains", { permissions: ["nativeMessaging"] })) {
        return setStatus("permission_required", "Grant the native messaging permission from the extension popup.");
      }
      if (browserName === "safari") {
        startSafariPoller();
        return status();
      }
      return await connect();
    } catch (error) {
      return setStatus("disconnected", `Could not check the MacControl connection: ${String(error?.message || error)}`);
    }
  }

  async function safariCall(message) {
    return await call(api.runtime, "sendNativeMessage", hostNames.safari, message);
  }

  function startSafariPoller() {
    if (safariPolling || browserName !== "safari") return;
    safariPolling = true;
    setStatus("connecting", "Waiting for the Safari extension to reach MacControl.");
    (async () => {
      while (safariPolling) {
        try {
          const incoming = await safariCall({ type: "poll" });
          if (incoming?.type === "idle" || incoming?.type === "request") {
            setStatus("connected", "Safari is connected to MacControl.");
          } else if (incoming?.type === "error") {
            setStatus("disconnected", incoming.message || "Safari could not reach MacControl.");
            await new Promise(resolve => setTimeout(resolve, 1500));
          }
          if (incoming?.type === "request" && typeof incoming.request_id === "string") {
            const response = await handle({ ...incoming.payload, request_id: incoming.request_id });
            await safariCall({ type: "response", request_id: incoming.request_id, result: response });
          }
        } catch (error) {
          setStatus("disconnected", `Safari could not reach MacControl: ${String(error?.message || error)}`);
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

  // MacControl drops a request by closing its connection, for example when the person removes its access. The page can
  // be busy for seconds before that, so check again right before anything changes.
  function requireWanted(isWanted) {
    if (!isWanted()) throw new Error("MacControl dropped this request before it was carried out.");
  }

  async function handle(request, isWanted = () => true) {
    const requestID = request?.request_id;
    const base = { request_id: requestID, ok: false, user_action_required: false };
    try {
      if (!request || typeof request !== "object") throw new Error("Invalid native request.");
      if (request.command === "diagnostics_ping") {
        if (typeof requestID !== "string"
          || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(requestID)) {
          throw new Error("Invalid diagnostics request identity.");
        }
        return { request_id: requestID, type: "diagnostics_pong", browser: browserName };
      }
      if (request.command === "tabs") {
        const tabs = await call(api.tabs, "query", {});
        const visible = [];
        let denied = false;
        for (const tab of tabs) {
          if (!Number.isInteger(tab.id)) continue;
          const authorized = await hasSitePermission(tab.url || "");
          if (authorized) visible.push({ tab_id: tab.id, authorized: true, url: redactURL(tab.url || ""), title: tab.title || "" });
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
        if (request.command === "navigate") {
          return { ...base, tab_id: request.tab_id, url: "", delivered: false, outcome_unknown: false,
            verified: false, user_action_required: true,
            message: "The current page has not been granted to the extension. Grant its site access in the browser extension controls before navigating." };
        }
        if (request.command === "download") {
          return downloadStartResult(base, request, "permission_required", "The current page has not been granted to the extension. Grant its site access in the browser extension controls before downloading.", { userActionRequired: true });
        }
        if (request.command === "download_status") {
          return downloadStatusResult(base, request, "permission_required", "The current page has not been granted to the extension.", { userActionRequired: true });
        }
        return { ...base, user_action_required: true,
          message: "This site has not been granted to the extension. Open its toolbar popup, grant this site's access, and connect MacControl." };
      }
      if (request.command === "navigate") {
        const destination = navigationURL(request.url);
        if (!destination) {
          return { ...base, tab_id: request.tab_id, url: "", delivered: false, outcome_unknown: false,
            verified: false, user_action_required: false,
            message: "url must be an absolute HTTP(S) URL without credentials, whitespace, or control characters." };
        }
        const redactedDestination = redactURL(destination);
        if (!await hasSitePermission(destination)) {
          return { ...base, tab_id: request.tab_id, url: redactedDestination, delivered: false, outcome_unknown: false,
            verified: false, user_action_required: true,
            message: "The destination origin has not been granted to the extension. Grant its site access in browser extension controls before navigating." };
        }

        // Re-read the supplied tab and both permissions immediately before changing it. Never create a tab.
        const currentTab = await call(api.tabs, "get", request.tab_id);
        if (!currentTab || !pageURL(currentTab.url || "") || !await hasSitePermission(currentTab.url || "") ||
            !await hasSitePermission(destination)) {
          return { ...base, tab_id: request.tab_id, url: redactedDestination, delivered: false, outcome_unknown: false,
            verified: false, user_action_required: true,
            message: "The current tab or destination permission changed before navigation. Recheck site access and retry." };
        }

        requireWanted(isWanted);
        try {
          const updated = await call(api.tabs, "update", request.tab_id, { url: destination });
          if (updated && Number.isInteger(updated.id) && updated.id !== request.tab_id) {
            throw new Error("The browser acknowledged an unexpected tab ID.");
          }
          return { ...base, ok: true, tab_id: request.tab_id, url: redactedDestination,
            delivered: true, outcome_unknown: false, verified: false, user_action_required: false,
            message: "The browser acknowledged tabs.update for this tab. Page load is not verified; inspect the tab or take a fresh snapshot." };
        } catch (error) {
          return { ...base, tab_id: request.tab_id, url: redactedDestination, delivered: null,
            outcome_unknown: true, verified: false, user_action_required: true,
            message: `Navigation may have been dispatched but its response was lost. Inspect the current tab or take a fresh snapshot before deciding whether to retry; do not retry blindly. Details: ${String(error?.message || error)}` };
        }
      }
      if (request.command === "download") return await startDownload(request, base, tab, isWanted);
      if (request.command === "download_status") return await readDownloadStatus(request, base);
      if (request.command === "snapshot") {
        const includeContent = request.include_content === true;
        const hasContentCursor = Object.prototype.hasOwnProperty.call(request, "content_cursor");
        if (hasContentCursor && (!includeContent || typeof request.content_cursor !== "string" ||
            !/^bcp-[0-9a-f]{48}$/.test(request.content_cursor))) {
          return { ...base, tab_id: request.tab_id, user_action_required: true,
            message: "A content cursor requires include_content:true and a valid cursor. Take a new snapshot." };
        }
        const authorizedURL = includeContent ? pageURL(tab.url || "") : null;
        const authorizedOrigin = includeContent ? pageOrigin(tab.url || "") : null;
        const result = await pageMessage(request.tab_id, { command: "snapshot", max_items: request.max_items,
          ...(includeContent ? { include_content: true } : {}),
          ...(hasContentCursor ? { content_cursor: request.content_cursor } : {}) });
        if (includeContent) {
          const documentIdentity = result?.document_identity;
          if (result?.content_cursor_error === true) {
            return { ...base, tab_id: request.tab_id, user_action_required: true,
              message: "The content cursor is stale, expired, already used, or belongs to a changed page. Take a new snapshot." };
          }
          if (!authorizedOrigin || !authorizedURL || typeof documentIdentity?.token !== "string" ||
              documentIdentity.token.length < 16 || documentIdentity.origin !== authorizedOrigin ||
              documentIdentity.href !== authorizedURL || !Number.isInteger(documentIdentity.mutation_epoch) ||
              (hasContentCursor && documentIdentity.mutation_tracking !== true)) {
            return { ...base, tab_id: request.tab_id, user_action_required: true,
              message: "The tab changed while reading visible page content. Take a new snapshot and retry." };
          }
          let currentIdentity;
          let currentTab;
          try {
            currentTab = await call(api.tabs, "get", request.tab_id);
          } catch {
            return { ...base, tab_id: request.tab_id, user_action_required: true,
              message: "The document identity changed or became unavailable while reading visible page content. Take a new snapshot and retry." };
          }
          let stillAuthorized = false;
          try { stillAuthorized = await hasSitePermission(currentTab?.url || ""); } catch { stillAuthorized = false; }
          try {
            currentIdentity = await call(api.tabs, "sendMessage", request.tab_id, { command: "identity" });
          } catch {
            return { ...base, tab_id: request.tab_id, user_action_required: true,
              message: "The document identity changed or became unavailable while reading visible page content. Take a new snapshot and retry." };
          }
          if (result?.next_content_cursor !== undefined &&
              (typeof result.next_content_cursor !== "string" || !/^bcp-[0-9a-f]{48}$/.test(result.next_content_cursor))) {
            return { ...base, tab_id: request.tab_id, user_action_required: true,
              message: "The page returned an invalid content cursor. Take a new snapshot and retry." };
          }
          const currentOrigin = pageOrigin(currentTab?.url || "");
          const currentURL = pageURL(currentTab?.url || "");
          if (!currentIdentity || typeof currentIdentity.token !== "string" || currentIdentity.token.length < 16 ||
              currentIdentity.token !== documentIdentity.token || currentIdentity.origin !== authorizedOrigin ||
              currentIdentity.href !== authorizedURL || currentIdentity.mutation_epoch !== documentIdentity.mutation_epoch ||
              currentOrigin !== authorizedOrigin || currentURL !== authorizedURL || !stillAuthorized) {
            return { ...base, tab_id: request.tab_id, user_action_required: true,
              message: "The tab navigated or its authorization changed while reading visible page content. Take a new snapshot and retry." };
          }
          const { document_identity: _documentIdentity, ...visibleResult } = result;
          return { ...base, message: snapshotReadMessage, ...visibleResult, ok: true, tab_id: request.tab_id,
            url: redactURL(currentTab.url || ""), title: currentTab.title || "" };
        }
        return { ...base, message: snapshotReadMessage, ...result, ok: true, tab_id: request.tab_id, url: redactURL(tab.url || ""), title: tab.title || "" };
      }
      if (request.command === "action") {
        await executeAgent(request.tab_id);
        requireWanted(isWanted);
        let result;
        let lost = "";
        try {
          result = await call(api.tabs, "sendMessage", request.tab_id, { command: "action", ref: request.ref,
            action: request.action, text: request.text });
        } catch (error) {
          lost = String(error?.message || error);
          // No page received the message, so nothing can have happened.
          if (/receiving end does not exist/i.test(lost)) throw error;
        }
        if (!result || typeof result !== "object") {
          return { ...base, tab_id: request.tab_id, action: request.action, delivered: null, outcome_unknown: true,
            verified: false, user_action_required: true,
            message: `The page may have performed the action, but its reply was lost. Take a fresh snapshot before deciding whether to retry; do not retry blindly.${lost ? ` Details: ${lost}` : ""}` };
        }
        return { ...base, ...result, ok: true, tab_id: request.tab_id, action: request.action };
      }
      throw new Error("Unsupported browser command.");
    } catch (error) {
      if (request?.command === "download") {
        return downloadStartResult(base, request, "unavailable",
          "The browser could not safely verify download permissions or session state; no download was dispatched.",
          { userActionRequired: true });
      }
      if (request?.command === "download_status") {
        return downloadStatusResult(base, request, "unavailable",
          "The browser could not safely verify download permissions or status.", { userActionRequired: true });
      }
      return { ...base, message: String(error?.message || error), delivered: false, verified: false };
    }
  }

  api.runtime.onMessage.addListener((message, sender) => {
    if (message?.kind === "maccontrol-connect") return popupConnect(message, sender);
    if (message?.kind === "maccontrol-grant-pending" && fromPopup(sender)) {
      pendingGrant = typeof message.origin === "string" ? { origin: message.origin, at: Date.now() } : null;
      return Promise.resolve(status());
    }
    if (message?.kind === "maccontrol-status") return Promise.resolve(status());
    return undefined;
  });
  if (browserName !== "safari") {
    api.permissions?.onAdded?.addListener(added => { permissionsAdded(added).catch(() => {}); });
  }
  api.runtime.onStartup?.addListener(() => { ensureConnected(); });
  api.runtime.onInstalled?.addListener(() => { ensureConnected(); });
  globalThis.MacControlBrowser = { connect, ensureConnected, status };
})();
