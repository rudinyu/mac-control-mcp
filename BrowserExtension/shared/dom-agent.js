// Runs in the extension's isolated world. It exposes a tiny fixed command set; MCP never supplies JavaScript.
(() => {
  const api = globalThis.browser || globalThis.chrome;
  if (globalThis.__macControlDOMAgent) return;
  globalThis.__macControlDOMAgent = true;
  const refs = globalThis.__macControlRefs instanceof Map ? globalThis.__macControlRefs : new Map();
  globalThis.__macControlRefs = refs;
  function createDocumentToken() {
    const randomUUID = globalThis.crypto?.randomUUID?.();
    if (typeof randomUUID === "string" && randomUUID.length >= 16) return randomUUID;
    return `doc-${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}-${Math.random().toString(36).slice(2)}`;
  }
  const documentToken = createDocumentToken();
  let snapshotGeneration = 0;
  const itemSelector = "a,button,input,textarea,select,[role],h1,h2,h3,h4";
  const contentSelector = "h1,h2,h3,h4,h5,h6,p,li,td,th";
  const maxText = 240;
  const maxPageText = 12000;
  const maxContentItems = 40;
  const maxContentText = 400;
  const maxContentPageText = 6000;
  const maxContentCandidates = 500;
  const maxTextNodes = 200;
  const maxTextNodeScanUnits = 8192;
  const maxTextScanUnitsPerRequest = 50000;
  const semanticEditorRoles = new Set([
    "textbox", "searchbox", "combobox", "spinbutton", "slider", "scrollbar", "progressbar", "meter"
  ]);
  const maxAncestorChecksPerRequest = 50000;
  let textScanState = {
    remaining: maxTextScanUnitsPerRequest,
    ancestorChecksRemaining: maxAncestorChecksPerRequest,
    ancestorCheckLimitReached: false,
    truncated: false
  };

  function consumeAncestorCheck() {
    if (textScanState.ancestorChecksRemaining <= 0) {
      textScanState.ancestorCheckLimitReached = true;
      textScanState.truncated = true;
      return false;
    }
    textScanState.ancestorChecksRemaining -= 1;
    return true;
  }

  function hasContentEditableAncestor(element) {
    for (let current = element; current instanceof Element; current = current.parentElement) {
      if (!consumeAncestorCheck()) return true;
      const value = current.getAttribute("contenteditable");
      if (value !== null && value.toLowerCase() !== "false") return true;
    }
    return false;
  }

  function isSemanticEditor(element) {
    const roles = String(element.getAttribute("role") || "").toLowerCase().split(/\s+/);
    return roles.some(role => semanticEditorRoles.has(role));
  }

  function isNativeFormControl(element) {
    return element.matches("input,textarea,select");
  }

  function hasSemanticEditorAncestor(element, preserveNativeSelf = false) {
    const preserveNativeControl = preserveNativeSelf && isNativeFormControl(element);
    for (let current = element; current instanceof Element; current = current.parentElement) {
      if (!consumeAncestorCheck()) return true;
      if (isSemanticEditor(current) && !preserveNativeControl) return true;
    }
    return false;
  }

  function hasHiddenAncestor(element) {
    for (let current = element; current instanceof Element; current = current.parentElement) {
      if (!consumeAncestorCheck()) return true;
      if (current.hidden || current.getAttribute("aria-hidden") === "true") return true;
      const style = getComputedStyle(current);
      if (style.display === "none" || style.visibility === "hidden" || style.visibility === "collapse" ||
          style.contentVisibility === "hidden" || style.opacity === "0") return true;
    }
    return false;
  }

  function elementBounds(element) {
    const rect = element.getBoundingClientRect();
    const left = Number(rect.left);
    const top = Number(rect.top);
    const width = Number(rect.width);
    const height = Number(rect.height);
    if (![left, top, width, height].every(Number.isFinite) || width <= 0 || height <= 0) return null;
    const right = Number.isFinite(Number(rect.right)) ? Number(rect.right) : left + width;
    const bottom = Number.isFinite(Number(rect.bottom)) ? Number(rect.bottom) : top + height;
    return right > left && bottom > top ? { left, top, right, bottom } : null;
  }

  function overflowClipBounds(element) {
    const rect = element.getBoundingClientRect();
    const left = Number(rect.left);
    const top = Number(rect.top);
    const clientLeft = Number(element.clientLeft);
    const clientTop = Number(element.clientTop);
    const clientWidth = Number(element.clientWidth);
    const clientHeight = Number(element.clientHeight);
    if (![left, top, clientLeft, clientTop, clientWidth, clientHeight].every(Number.isFinite)) return null;
    return {
      left: left + clientLeft,
      top: top + clientTop,
      right: left + clientLeft + Math.max(0, clientWidth),
      bottom: top + clientTop + Math.max(0, clientHeight)
    };
  }

  function hasExplicitClip(style) {
    const clip = String(style.clip || "auto").trim().toLowerCase();
    const clipPath = String(style.clipPath || style.webkitClipPath || "none").trim().toLowerCase();
    return clip !== "auto" || clipPath !== "none";
  }

  function overflowAxes(style) {
    const clippedValues = ["auto", "clip", "hidden", "overlay", "scroll"];
    const fallback = style.overflow || "visible";
    return {
      x: clippedValues.includes(style.overflowX || fallback),
      y: clippedValues.includes(style.overflowY || fallback)
    };
  }

  function fullyInsideOverflowClip(bounds, clip, axes) {
    if (!clip) return false;
    return (!axes.x || (bounds.left >= clip.left && bounds.right <= clip.right)) &&
      (!axes.y || (bounds.top >= clip.top && bounds.bottom <= clip.bottom));
  }

  function visible(element) {
    return element instanceof Element && !hasHiddenAncestor(element) && Boolean(elementBounds(element));
  }

  function fullyInsideViewport(bounds) {
    const width = Number(globalThis.innerWidth);
    const height = Number(globalThis.innerHeight);
    if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) return false;
    return bounds.left >= 0 && bounds.top >= 0 && bounds.right <= width && bounds.bottom <= height;
  }

  function visibleTextElement(element) {
    if (textScanState.ancestorCheckLimitReached || !visible(element)) return false;
    const bounds = elementBounds(element);
    if (!bounds || !fullyInsideViewport(bounds)) return false;
    for (let current = element; current instanceof Element; current = current.parentElement) {
      if (!consumeAncestorCheck()) return false;
      const style = getComputedStyle(current);
      if (hasExplicitClip(style)) return false;
      const axes = overflowAxes(style);
      if (!axes.x && !axes.y) continue;
      // An element can clip its own contents, so its text is not safe to read as a whole.
      if (current === element) return false;
      if (!fullyInsideOverflowClip(bounds, overflowClipBounds(current), axes)) return false;
    }
    return true;
  }

  function forbiddenTextElement(element) {
    if (!(element instanceof Element)) return false;
    for (let current = element; current instanceof Element; current = current.parentElement) {
      if (!consumeAncestorCheck()) return true;
      if (current.matches("input,textarea,select,script,style,template") || current.isContentEditable ||
          hasContentEditableAncestor(current) || isSemanticEditor(current)) return true;
    }
    return false;
  }

  function transparentTextColor(color) {
    const value = String(color || "").trim().toLowerCase();
    if (value === "transparent") return true;
    const slash = value.match(/\/\s*([+-]?(?:\d*\.\d+|\d+\.?\d*)%?)\s*\)?$/);
    if (slash) return Number.parseFloat(slash[1]) === 0;
    if (value.startsWith("rgba(")) {
      const components = value.slice(5, -1).split(",");
      return components.length === 4 && Number.parseFloat(components[3]) === 0;
    }
    return false;
  }

  function textNodeHasTransparentColor(node) {
    const parent = node.parentElement;
    return !parent || transparentTextColor(getComputedStyle(parent).color);
  }

  function safeTextNode(node, root) {
    for (let current = node.parentElement; current instanceof Element; current = current.parentElement) {
      if (!consumeAncestorCheck()) return false;
      if (current.matches("input,textarea,select,script,style,template") || hasContentEditableAncestor(current) ||
          hasSemanticEditorAncestor(current) || !visibleTextElement(current)) return false;
      if (current === root) return true;
    }
    return false;
  }

  function normalizeTextNodeValue(rawValue, maxOutputUnits) {
    const raw = String(rawValue || "");
    if (!raw.length) return { text: "", truncated: false, budgetLimited: false };
    const available = textScanState.remaining;
    const budget = Math.min(maxTextNodeScanUnits, available);
    if (budget <= 0) {
      textScanState.truncated = true;
      return { text: "", truncated: true, budgetLimited: true };
    }
    const scanLimit = Math.min(raw.length, budget);
    let text = "";
    let index = 0;
    let pendingSpace = false;
    let truncated = raw.length > scanLimit;
    let outputLimited = false;
    while (index < scanLimit) {
      const unit = raw.charCodeAt(index);
      if (/\s/.test(raw[index])) {
        if (text) pendingSpace = true;
        index += 1;
        continue;
      }

      let character;
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        if (index + 1 < scanLimit) {
          const next = raw.charCodeAt(index + 1);
          if (next >= 0xDC00 && next <= 0xDFFF) {
            character = raw.slice(index, index + 2);
            index += 2;
          } else {
            character = "\uFFFD";
            index += 1;
          }
        } else if (index + 1 < raw.length) {
          index += 1;
          truncated = true;
          break;
        } else {
          character = "\uFFFD";
          index += 1;
        }
      } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
        character = "\uFFFD";
        index += 1;
      } else {
        character = raw[index];
        index += 1;
      }

      const addition = `${pendingSpace ? " " : ""}${character}`;
      if (text.length + addition.length > maxOutputUnits) {
        truncated = true;
        outputLimited = true;
        break;
      }
      text += addition;
      pendingSpace = false;
    }
    textScanState.remaining = Math.max(0, textScanState.remaining - index);
    if (index < raw.length) truncated = true;
    if (truncated) textScanState.truncated = true;
    const budgetLimited = !outputLimited && available < maxTextNodeScanUnits &&
      raw.length > available && index >= scanLimit;
    return { text, truncated, budgetLimited };
  }

  function visibleText(element, maxChars, maxNodes = maxTextNodes) {
    if (!visibleTextElement(element) || forbiddenTextElement(element)) return { text: "", truncated: false };
    const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
    let text = "";
    let visited = 0;
    let truncated = false;
    let budgetLimited = false;
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      visited += 1;
      if (visited > maxNodes) { truncated = true; break; }
      if (!safeTextNode(node, element) || textNodeHasTransparentColor(node)) continue;
      const separator = text ? " " : "";
      const remaining = maxChars - text.length - separator.length;
      if (remaining <= 0) { truncated = true; break; }
      const normalized = normalizeTextNodeValue(node.nodeValue, remaining);
      if (normalized.text) text += `${separator}${normalized.text}`;
      if (normalized.budgetLimited) budgetLimited = true;
      if (normalized.truncated) { truncated = true; break; }
    }
    return { text, truncated, budgetLimited };
  }

  function textAttribute(element) {
    const label = element.getAttribute("aria-label") || element.getAttribute("title") ||
      element.getAttribute("placeholder") || element.getAttribute("alt") || "";
    return normalizeTextNodeValue(label, maxText);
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

  function readLabel(element) {
    if (hasContentEditableAncestor(element) || hasSemanticEditorAncestor(element, true) ||
        element.matches("script,style,template")) return { text: "", budgetLimited: false, withheld: false };
    if (!visibleTextElement(element)) return { text: "", budgetLimited: false, withheld: true };
    const label = textAttribute(element);
    if (label.text) return { ...label, withheld: false };
    if (element.getAttribute("aria-label") || element.getAttribute("title") ||
        element.getAttribute("placeholder") || element.getAttribute("alt")) return { ...label, withheld: false };
    if (element.matches("input,textarea,select")) return { text: "", budgetLimited: false, withheld: false };
    return { ...visibleText(element, maxText), withheld: false };
  }

  function labelOf(element) {
    return readLabel(element).text;
  }

  function typeOf(element) {
    if (element instanceof HTMLInputElement) return element.type.toLowerCase();
    if (element instanceof HTMLButtonElement) return element.type.toLowerCase();
    return null;
  }

  function disabledOf(element) {
    return Boolean(element.disabled || element.getAttribute("aria-disabled") === "true" || element.matches(":disabled"));
  }

  function fingerprint(element, label = labelOf(element)) {
    return {
      tag: element.tagName.toLowerCase(),
      role: roleOf(element),
      label,
      type: typeOf(element),
      disabled: disabledOf(element),
      readOnly: Boolean(element.readOnly),
      href: element instanceof HTMLAnchorElement ? element.href : null
    };
  }

  function refFor(element, targetFingerprint = fingerprint(element)) {
    const random = globalThis.crypto?.randomUUID?.().replace(/-/g, "") ||
      Math.random().toString(36).slice(2) + Math.random().toString(36).slice(2);
    const ref = `mc-${random.slice(0, 32)}`;
    refs.set(ref, { element, generation: snapshotGeneration, fingerprint: targetFingerprint });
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
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      if (!visible(element)) {
        if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
        continue;
      }
      if (hasContentEditableAncestor(element) || hasSemanticEditorAncestor(element, true) ||
          element.matches("script,style,template")) continue;
      if (element instanceof HTMLInputElement && element.type.toLowerCase() === "password") continue;
      const label = readLabel(element);
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      if (label.budgetLimited) {
        truncated = true;
        break;
      }
      const text = label.text;
      const role = roleOf(element);
      const withheldControlRef = label.withheld && (role === "link" || isNativeFormControl(element));
      if (!text && !["checkbox", "radio", "button", "combobox", "textbox"].includes(role) &&
          !withheldControlRef) continue;
      const item = { role, text, tag: element.tagName.toLowerCase() };
      if (element instanceof HTMLInputElement) {
        item.type = element.type.toLowerCase();
        item.disabled = Boolean(element.disabled);
        if (["checkbox", "radio"].includes(item.type)) item.checked = element.checked;
      } else if (element instanceof HTMLButtonElement) item.disabled = Boolean(element.disabled);
      const size = JSON.stringify({ ...item, ref: `mc-${"a".repeat(32)}` }).length;
      if (items.length >= maxItems || used + size > maxPageText) { truncated = true; break; }
      item.ref = refFor(element, fingerprint(element, text));
      items.push(item);
      used += size;
    }
    if (textScanState.truncated) truncated = true;
    return { items, truncated };
  }

  function contentType(element) {
    const tag = element.tagName.toLowerCase();
    if (/^h[1-6]$/.test(tag)) return "heading";
    if (tag === "p") return "paragraph";
    if (tag === "li" && element.parentElement && element.parentElement.matches("ul,ol")) return "list_item";
    if (tag === "td" || tag === "th") return "table_cell";
    return null;
  }

  function visibleContent() {
    const content = [];
    const candidates = document.querySelectorAll(contentSelector);
    let used = 0;
    let truncated = false;
    let scanned = 0;
    for (const element of candidates) {
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      if (scanned >= maxContentCandidates) { truncated = true; break; }
      scanned += 1;
      if (content.length >= maxContentItems) { truncated = true; break; }
      if (!contentType(element) || !visibleTextElement(element) || forbiddenTextElement(element)) {
        if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
        continue;
      }
      const remaining = Math.max(0, maxContentPageText - used);
      const extracted = visibleText(element, Math.min(maxContentText, remaining));
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      if (!extracted.text) {
        if (extracted.truncated) truncated = true;
        continue;
      }
      content.push({ type: contentType(element), text: extracted.text });
      used += extracted.text.length;
      if (extracted.truncated) truncated = true;
    }
    if (textScanState.truncated) truncated = true;
    return { content, content_truncated: truncated };
  }

  function documentIdentity() {
    return { token: documentToken, origin: globalThis.location?.origin || "" };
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
    if (request?.command === "identity") return Promise.resolve(documentIdentity());
    if (request?.command === "snapshot") {
      textScanState = { remaining: maxTextScanUnitsPerRequest,
        ancestorChecksRemaining: maxAncestorChecksPerRequest, ancestorCheckLimitReached: false, truncated: false };
      const result = snapshot(Math.max(1, Math.min(100, Number(request.max_items) || 60)));
      if (request.include_content === true) {
        const content = visibleContent();
        return Promise.resolve({ ...result, ...content, truncated: result.truncated || textScanState.truncated,
          document_identity: documentIdentity() });
      }
      return Promise.resolve(result);
    }
    if (request?.command === "action") {
      textScanState = { remaining: maxTextScanUnitsPerRequest,
        ancestorChecksRemaining: maxAncestorChecksPerRequest, ancestorCheckLimitReached: false, truncated: false };
      return Promise.resolve(action(request));
    }
    return undefined;
  });
})();
