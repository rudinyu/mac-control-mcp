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
  const contentCursors = new Map();
  const contentQueryVersion = 1;
  const contentCursorLifetimeMs = 30_000;
  const maxContentCursors = 32;
  const contentCursorPattern = /^bcp-[0-9a-f]{48}$/;
  let mutationEpoch = 0;
  let mutationTrackingAvailable = false;
  let mutationObserver = null;
  if (typeof globalThis.MutationObserver === "function") {
    try {
      mutationObserver = new globalThis.MutationObserver(() => { mutationEpoch += 1; });
      mutationObserver.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
      mutationTrackingAvailable = true;
    } catch {
      mutationObserver = null;
    }
  }
  const itemSelector = "a,button,input,textarea,select,[role],[contenteditable],h1,h2,h3,h4";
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
    characterScanBudgetExhausted: false,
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

  function explicitContentEditableMode(element) {
    const value = element.getAttribute("contenteditable");
    if (value === null) return null;
    const normalized = value.toLowerCase();
    if (["true", "plaintext-only", "false"].includes(normalized)) return normalized;
    return "unsupported";
  }

  function isContentEditableHost(element) {
    const mode = explicitContentEditableMode(element);
    if (mode !== "true" && mode !== "plaintext-only") return false;
    return !(element.parentElement instanceof Element && element.parentElement.isContentEditable);
  }

  function isSemanticEditor(element) {
    const roles = String(element.getAttribute("role") || "").toLowerCase().split(/\s+/);
    return roles.some(role => semanticEditorRoles.has(role));
  }

  function isNativeFormControl(element) {
    return element.matches("input,textarea,select");
  }

  function hasSemanticEditorAncestor(element, preserveNativeSelf = false, includeSelf = true) {
    const preserveNativeControl = preserveNativeSelf && isNativeFormControl(element);
    for (let current = includeSelf ? element : element.parentElement;
      current instanceof Element; current = current.parentElement) {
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

  // ownText: whether the text is drawn inside the element. A field's name comes from its attributes, and browsers clip
  // the contents of every text field, menu and file field by default.
  function visibleTextElement(element, ownText = true) {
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
      if (current === element) {
        if (ownText) return false;
        continue;
      }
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
      textScanState.characterScanBudgetExhausted = true;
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
    const scanBudgetExhausted = !outputLimited && raw.length > scanLimit && index >= scanLimit;
    if (textScanState.remaining === 0 || scanBudgetExhausted) {
      textScanState.characterScanBudgetExhausted = true;
    }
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
    if (isContentEditableHost(element)) return "textbox";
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
    if (isContentEditableHost(element)) {
      if (!visibleTextElement(element) || hasSemanticEditorAncestor(element, false, false)) {
        return { text: "", budgetLimited: false, withheld: true };
      }
      const externalName = contentEditableExternalName(element);
      return { ...externalName, withheld: !externalName.text };
    }
    if (hasContentEditableAncestor(element) || hasSemanticEditorAncestor(element, true) ||
        element.matches("script,style,template")) return { text: "", budgetLimited: false, withheld: false };
    if (!visibleTextElement(element, !element.matches("input,textarea,select"))) {
      return { text: "", budgetLimited: false, withheld: true };
    }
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

  function contentEditableExternalName(element) {
    return normalizeTextNodeValue(
      element.getAttribute("aria-label") || element.getAttribute("title") || "", maxText
    );
  }

  function typeOf(element) {
    if (element instanceof HTMLInputElement) return element.type.toLowerCase();
    if (element instanceof HTMLButtonElement) return element.type.toLowerCase();
    return null;
  }

  function disabledOf(element) {
    return Boolean(element.disabled || (isContentEditableHost(element) && element.hasAttribute("disabled")) ||
      element.getAttribute("aria-disabled") === "true" || element.matches(":disabled"));
  }

  function readOnlyOf(element) {
    return Boolean(element.readOnly ||
      (isContentEditableHost(element) && element.getAttribute("aria-readonly") === "true"));
  }

  function fingerprint(element, label = labelOf(element)) {
    const editingHost = isContentEditableHost(element);
    return {
      tag: element.tagName.toLowerCase(),
      role: roleOf(element),
      label,
      type: typeOf(element),
      disabled: disabledOf(element),
      readOnly: readOnlyOf(element),
      editingHost,
      editingMode: editingHost ? explicitContentEditableMode(element) : null,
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
      const hasContentEditableAttribute = element.hasAttribute("contenteditable");
      const explicitEditMode = explicitContentEditableMode(element);
      const editingHost = isContentEditableHost(element);
      if (hasContentEditableAttribute && explicitEditMode !== "false" && !editingHost) continue;
      if (hasContentEditableAttribute && explicitEditMode === "false" &&
          !element.matches("a,button,input,textarea,select,[role],h1,h2,h3,h4")) continue;
      if (editingHost) {
        if (hasSemanticEditorAncestor(element, false, false) || element.matches("script,style,template")) continue;
      } else if (hasContentEditableAncestor(element) || hasSemanticEditorAncestor(element, true) ||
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
      if (editingHost && (!text || label.withheld)) continue;
      const withheldControlRef = label.withheld && (role === "link" || isNativeFormControl(element));
      if (!text && !["checkbox", "radio", "button", "combobox", "textbox"].includes(role) &&
          !withheldControlRef) continue;
      const item = { role, text, tag: element.tagName.toLowerCase() };
      if (element instanceof HTMLInputElement) {
        item.type = element.type.toLowerCase();
        item.disabled = Boolean(element.disabled);
        if (["checkbox", "radio"].includes(item.type)) item.checked = element.checked;
        if (item.type === "file") item.file_selected = element.files.length > 0;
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

  function visibleContent(startPosition = { index: 0, textOffset: 0 }) {
    const content = [];
    const candidates = document.querySelectorAll(contentSelector);
    let used = 0;
    let truncated = false;
    let scanned = 0;
    let candidateIndex = startPosition.index;
    let nextPosition = null;
    for (; candidateIndex < candidates.length;) {
      if (scanned >= maxContentCandidates || content.length >= maxContentItems || used >= maxContentPageText) {
        truncated = true;
        nextPosition = { index: candidateIndex, textOffset: 0 };
        break;
      }
      const currentIndex = candidateIndex;
      const element = candidates[candidateIndex];
      candidateIndex += 1;
      scanned += 1;
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      if (!contentType(element) || !visibleTextElement(element) || forbiddenTextElement(element)) {
        if (currentIndex === startPosition.index && startPosition.textOffset > 0) {
          return { content: [], content_truncated: true, cursor_error: true };
        }
        if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
        continue;
      }
      const extracted = visibleText(element, maxContentText);
      if (textScanState.ancestorCheckLimitReached) { truncated = true; break; }
      const textOffset = currentIndex === startPosition.index ? startPosition.textOffset : 0;
      if (textOffset > extracted.text.length) {
        return { content: [], content_truncated: true, cursor_error: true };
      }
      if (!extracted.text) {
        if (textOffset > 0) return { content: [], content_truncated: true, cursor_error: true };
        if (extracted.truncated) truncated = true;
        continue;
      }
      const suffix = extracted.text.slice(textOffset);
      const remaining = Math.max(0, maxContentPageText - used);
      let chunkLength = Math.min(suffix.length, remaining);
      if (chunkLength > 0 && chunkLength < suffix.length) {
        const lastUnit = suffix.charCodeAt(chunkLength - 1);
        const nextUnit = suffix.charCodeAt(chunkLength);
        if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF && nextUnit >= 0xDC00 && nextUnit <= 0xDFFF) {
          chunkLength -= 1;
        }
      }
      const text = suffix.slice(0, chunkLength);
      if (text) {
        content.push({ type: contentType(element), text });
        used += text.length;
      }
      if (extracted.truncated) truncated = true;
      if (textOffset + chunkLength < extracted.text.length) {
        truncated = true;
        nextPosition = { index: currentIndex, textOffset: textOffset + chunkLength };
        break;
      }
    }
    if (textScanState.truncated) truncated = true;
    const progressed = nextPosition && (nextPosition.index > startPosition.index ||
      (nextPosition.index === startPosition.index && nextPosition.textOffset > startPosition.textOffset));
    return { content, content_truncated: truncated, next_position: progressed ? nextPosition : null };
  }

  function documentIdentity() {
    return { token: documentToken, origin: globalThis.location?.origin || "",
      href: globalThis.location?.href || "", mutation_epoch: mutationEpoch,
      mutation_tracking: mutationTrackingAvailable };
  }

  function pruneContentCursors() {
    const now = Date.now();
    for (const [token, state] of contentCursors) {
      if (state.expiresAt <= now) contentCursors.delete(token);
    }
    while (contentCursors.size >= maxContentCursors) {
      const oldest = contentCursors.keys().next().value;
      if (oldest === undefined) break;
      contentCursors.delete(oldest);
    }
  }

  function issueContentCursor(position, epoch) {
    if (!mutationTrackingAvailable || !globalThis.crypto || typeof globalThis.crypto.getRandomValues !== "function") return null;
    pruneContentCursors();
    const bytes = new Uint8Array(24);
    try { globalThis.crypto.getRandomValues(bytes); } catch { return null; }
    const token = `bcp-${Array.from(bytes, value => value.toString(16).padStart(2, "0")).join("")}`;
    if (!contentCursorPattern.test(token) || contentCursors.has(token)) return null;
    contentCursors.set(token, {
      index: position.index,
      textOffset: position.textOffset,
      mutationEpoch: epoch,
      documentToken,
      documentHref: globalThis.location?.href || "",
      queryVersion: contentQueryVersion,
      expiresAt: Date.now() + contentCursorLifetimeMs
    });
    return token;
  }

  function consumeContentCursor(token) {
    if (typeof token !== "string" || !contentCursorPattern.test(token)) return null;
    const state = contentCursors.get(token);
    if (!state) return null;
    contentCursors.delete(token);
    if (state.expiresAt <= Date.now() || state.documentToken !== documentToken ||
        state.documentHref !== (globalThis.location?.href || "") ||
        state.queryVersion !== contentQueryVersion || !mutationTrackingAvailable ||
        state.mutationEpoch !== mutationEpoch || !Number.isInteger(state.index) || state.index < 0 ||
        !Number.isInteger(state.textOffset) || state.textOffset < 0 || state.textOffset > maxContentText) {
      return null;
    }
    return { index: state.index, textOffset: state.textOffset, mutationEpoch: state.mutationEpoch };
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
    const currentLabel = entry.fingerprint.editingHost
      ? contentEditableExternalName(element).text
      : labelOf(element);
    const current = fingerprint(element, currentLabel);
    if (JSON.stringify(current) !== JSON.stringify(entry.fingerprint)) {
      return { delivered: false, verified: false, message: "The snapshot target changed; take a new DOM snapshot." };
    }
    switch (request.action) {
      case "click":
        if (element instanceof HTMLInputElement && element.type.toLowerCase() === "file") {
          return { delivered: false, outcome_unknown: false, verified: false,
            fallback: "computer_use_visual",
            message: "Take a fresh mac_computer_use screenshot of the browser, then use its screenshot-anchored visual UI to open the native file chooser and select only the user-designated file. This action does not select or upload files." };
        }
        if (!(element instanceof HTMLButtonElement || element instanceof HTMLAnchorElement ||
              element.matches("input[type=button],input[type=submit],input[type=reset],[role=button],[role=link]"))) {
          return { delivered: false, verified: false, message: "The ref is not a button or link." };
        }
        if (disabledOf(element)) return { delivered: false, verified: false, message: "The button is disabled." };
        element.click();
        return { delivered: true, verified: false, message: "Click was delivered; inspect the page to confirm its effect." };
      case "fill_text": {
        const editingHost = isContentEditableHost(element);
        if ((!editingHost && !(element instanceof HTMLInputElement || element instanceof HTMLTextAreaElement)) ||
            (element instanceof HTMLInputElement && ["password", "hidden", "file", "checkbox", "radio", "button", "submit", "reset"].includes(element.type.toLowerCase()))) {
          return { delivered: false, verified: false, message: "The ref is not a supported non-password text field." };
        }
        if (disabledOf(element) || readOnlyOf(element)) return { delivered: false, verified: false, message: "The text field is disabled or read-only." };
        const value = String(request.text || "");
        if (editingHost) {
          try {
            element.textContent = value;
            element.dispatchEvent(new Event("input", { bubbles: true }));
            element.dispatchEvent(new Event("change", { bubbles: true }));
            const verified = element.textContent === value;
            return { delivered: true, verified,
              message: verified ? "Text was set." : "Text input was delivered; read-back did not match." };
          } catch {
            return { delivered: null, verified: false, message: "The text editor update outcome is unknown." };
          }
        }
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
        // A click sends the page the same events as a person's click; frameworks such as React ignore a state set by script.
        if (element.checked !== (request.action === "check")) element.click();
        return { delivered: true, verified: element.checked === (request.action === "check"),
          message: element.checked === (request.action === "check") ? "Checkbox state was read back." :
            "The checkbox was clicked, but the page did not keep the requested state." };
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
      const hasCursor = Object.prototype.hasOwnProperty.call(request, "content_cursor");
      if (hasCursor && (request.include_content !== true || typeof request.content_cursor !== "string")) {
        return Promise.resolve({ items: [], truncated: false, content_cursor_error: true,
          document_identity: documentIdentity() });
      }
      const startPosition = hasCursor ? consumeContentCursor(request.content_cursor) : { index: 0, textOffset: 0 };
      if (!startPosition) {
        return Promise.resolve({ items: [], truncated: false, content_cursor_error: true,
          document_identity: documentIdentity() });
      }
      if (hasCursor && !mutationTrackingAvailable) {
        return Promise.resolve({ items: [], truncated: false, content_cursor_error: true,
          document_identity: documentIdentity() });
      }
      textScanState = { remaining: maxTextScanUnitsPerRequest, characterScanBudgetExhausted: false,
        ancestorChecksRemaining: maxAncestorChecksPerRequest, ancestorCheckLimitReached: false, truncated: false };
      const result = snapshot(Math.max(1, Math.min(100, Number(request.max_items) || 60)));
      if (request.include_content === true) {
        const initialMutationEpoch = mutationEpoch;
        const content = visibleContent(startPosition);
        if (content.cursor_error || mutationEpoch !== initialMutationEpoch ||
            (hasCursor && startPosition.mutationEpoch !== initialMutationEpoch)) {
          return Promise.resolve({ items: [], truncated: false, content_cursor_error: true,
            document_identity: documentIdentity() });
        }
        const continuationSafe = !textScanState.characterScanBudgetExhausted && !textScanState.ancestorCheckLimitReached;
        const nextContentCursor = continuationSafe && content.next_position &&
          issueContentCursor(content.next_position, initialMutationEpoch);
        const { next_position: _nextPosition, cursor_error: _cursorError, ...visibleContentResult } = content;
        return Promise.resolve({ ...result, ...visibleContentResult,
          ...(nextContentCursor ? { next_content_cursor: nextContentCursor } : {}),
          truncated: result.truncated || textScanState.truncated, document_identity: documentIdentity() });
      }
      if (hasCursor) {
        return Promise.resolve({ items: [], truncated: false, content_cursor_error: true,
          document_identity: documentIdentity() });
      }
      return Promise.resolve(result);
    }
    if (request?.command === "action") {
      textScanState = { remaining: maxTextScanUnitsPerRequest, characterScanBudgetExhausted: false,
        ancestorChecksRemaining: maxAncestorChecksPerRequest, ancestorCheckLimitReached: false, truncated: false };
      return Promise.resolve(action(request));
    }
    return undefined;
  });
})();
