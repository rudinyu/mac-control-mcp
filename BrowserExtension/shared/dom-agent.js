// Runs in the extension's isolated world. It exposes a tiny fixed command set; MCP never supplies JavaScript.
(() => {
  const api = globalThis.browser || globalThis.chrome;
  if (globalThis.__macControlDOMAgent) return;
  globalThis.__macControlDOMAgent = true;
  const refs = globalThis.__macControlRefs instanceof Map ? globalThis.__macControlRefs : new Map();
  globalThis.__macControlRefs = refs;
  let snapshotGeneration = 0;
  const itemSelector = "a,button,input,textarea,select,[role],h1,h2,h3,h4";
  const maxText = 240;
  const maxPageText = 12000;

  function visible(element) {
    if (!(element instanceof Element)) return false;
    const style = getComputedStyle(element);
    const rect = element.getBoundingClientRect();
    return style.display !== "none" && style.visibility !== "hidden" && rect.width > 0 && rect.height > 0;
  }

  function roleOf(element) {
    const explicit = element.getAttribute("role");
    if (explicit) return explicit;
    if (element instanceof HTMLButtonElement) return "button";
    if (element instanceof HTMLAnchorElement) return "link";
    if (element instanceof HTMLInputElement) return element.type === "submit" ? "button" : element.type;
    if (element instanceof HTMLTextAreaElement) return "textbox";
    if (element instanceof HTMLSelectElement) return "combobox";
    if (/^H[1-4]$/.test(element.tagName)) return "heading";
    return element.tagName.toLowerCase();
  }

  function labelOf(element) {
    const label = element.getAttribute("aria-label") || element.getAttribute("title") ||
      element.getAttribute("placeholder") || element.getAttribute("alt") || element.innerText || "";
    return String(label).replace(/\s+/g, " ").trim().slice(0, maxText);
  }

  function typeOf(element) {
    if (element instanceof HTMLInputElement) return element.type.toLowerCase();
    if (element instanceof HTMLButtonElement) return element.type.toLowerCase();
    return null;
  }

  function disabledOf(element) {
    return Boolean(element.disabled || element.getAttribute("aria-disabled") === "true" || element.matches(":disabled"));
  }

  function fingerprint(element) {
    return {
      tag: element.tagName.toLowerCase(),
      role: roleOf(element),
      label: labelOf(element),
      type: typeOf(element),
      disabled: disabledOf(element),
      readOnly: Boolean(element.readOnly),
      href: element instanceof HTMLAnchorElement ? element.href : null
    };
  }

  function refFor(element) {
    const random = globalThis.crypto?.randomUUID?.().replace(/-/g, "") ||
      Math.random().toString(36).slice(2) + Math.random().toString(36).slice(2);
    const ref = `mc-${random.slice(0, 32)}`;
    refs.set(ref, { element, generation: snapshotGeneration, fingerprint: fingerprint(element) });
    while (refs.size > 500) refs.delete(refs.keys().next().value);
    return ref;
  }

  function snapshot(maxItems) {
    snapshotGeneration += 1;
    refs.clear();
    const items = [];
    let used = 0;
    let truncated = false;
    for (const element of document.querySelectorAll(itemSelector)) {
      if (!visible(element)) continue;
      if (element instanceof HTMLInputElement && element.type.toLowerCase() === "password") continue;
      const text = labelOf(element);
      const role = roleOf(element);
      if (!text && !["checkbox", "radio", "button", "combobox", "textbox"].includes(role)) continue;
      const item = { role, text, tag: element.tagName.toLowerCase() };
      if (element instanceof HTMLInputElement) {
        item.type = element.type.toLowerCase();
        item.disabled = Boolean(element.disabled);
        if (["checkbox", "radio"].includes(item.type)) item.checked = element.checked;
      } else if (element instanceof HTMLButtonElement) item.disabled = Boolean(element.disabled);
      const size = JSON.stringify({ ...item, ref: `mc-${"a".repeat(32)}` }).length;
      if (items.length >= maxItems || used + size > maxPageText) { truncated = true; break; }
      item.ref = refFor(element);
      items.push(item);
      used += size;
    }
    return { items, truncated };
  }

  function findRef(ref) {
    if (typeof ref !== "string" || !/^mc-[A-Za-z0-9_-]{8,80}$/.test(ref)) return null;
    const entry = refs.get(ref);
    return entry?.generation === snapshotGeneration ? entry : null;
  }

  function action(request) {
    const entry = findRef(request.ref);
    const element = entry?.element;
    if (!entry || !element || !element.isConnected || !visible(element)) {
      return { delivered: false, verified: false, message: "The snapshot ref is stale; take a new DOM snapshot." };
    }
    const current = fingerprint(element);
    if (JSON.stringify(current) !== JSON.stringify(entry.fingerprint)) {
      return { delivered: false, verified: false, message: "The snapshot target changed; take a new DOM snapshot." };
    }
    switch (request.action) {
      case "click":
        if (!(element instanceof HTMLButtonElement || element instanceof HTMLAnchorElement ||
              element.matches("input[type=button],input[type=submit],input[type=reset],[role=button],[role=link]"))) {
          return { delivered: false, verified: false, message: "The ref is not a button or link." };
        }
        if (disabledOf(element)) return { delivered: false, verified: false, message: "The button is disabled." };
        element.click();
        return { delivered: true, verified: false, message: "Click was delivered; inspect the page to confirm its effect." };
      case "fill_text": {
        if (!(element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement) ||
            (element instanceof HTMLInputElement && ["password", "hidden", "file", "checkbox", "radio", "button", "submit", "reset"].includes(element.type.toLowerCase()))) {
          return { delivered: false, verified: false, message: "The ref is not a supported non-password text field." };
        }
        if (disabledOf(element) || element.readOnly) return { delivered: false, verified: false, message: "The text field is disabled or read-only." };
        const value = String(request.text || "");
        const prototype = element instanceof HTMLInputElement ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
        Object.getOwnPropertyDescriptor(prototype, "value").set.call(element, value);
        element.dispatchEvent(new Event("input", { bubbles: true }));
        element.dispatchEvent(new Event("change", { bubbles: true }));
        return { delivered: true, verified: element.value === value, message: element.value === value ? "Text was set and read back." : "Text input was delivered; read-back did not match." };
      }
      case "check":
      case "uncheck":
        if (!(element instanceof HTMLInputElement) || element.type.toLowerCase() !== "checkbox") {
          return { delivered: false, verified: false, message: "The ref is not a checkbox." };
        }
        if (disabledOf(element)) return { delivered: false, verified: false, message: "The checkbox is disabled." };
        element.checked = request.action === "check";
        element.dispatchEvent(new Event("input", { bubbles: true }));
        element.dispatchEvent(new Event("change", { bubbles: true }));
        return { delivered: true, verified: element.checked === (request.action === "check"), message: "Checkbox state was read back." };
      case "select_option": {
        if (!(element instanceof HTMLSelectElement)) return { delivered: false, verified: false, message: "The ref is not a select list." };
        if (disabledOf(element)) return { delivered: false, verified: false, message: "The select list is disabled." };
        const option = Array.from(element.options).find(entry => entry.value === request.text || entry.text === request.text);
        if (!option) return { delivered: false, verified: false, message: "No option matched the supplied value or label." };
        element.value = option.value;
        element.dispatchEvent(new Event("input", { bubbles: true }));
        element.dispatchEvent(new Event("change", { bubbles: true }));
        return { delivered: true, verified: element.value === option.value, message: "Selection was read back." };
      }
      case "scroll_into_view":
        element.scrollIntoView({ block: "center", inline: "nearest" });
        return { delivered: true, verified: true, message: "The element was scrolled into view." };
      default:
        return { delivered: false, verified: false, message: "Unsupported structured action." };
    }
  }

  api.runtime.onMessage.addListener(request => {
    if (request?.command === "snapshot") return Promise.resolve(snapshot(Math.max(1, Math.min(100, Number(request.max_items) || 60))));
    if (request?.command === "action") return Promise.resolve(action(request));
    return undefined;
  });
})();
