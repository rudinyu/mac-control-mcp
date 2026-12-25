const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const root = path.resolve(__dirname, "..");
const domAgentSource = fs.readFileSync(path.join(root, "BrowserExtension/shared/dom-agent.js"), "utf8");
const popupSource = fs.readFileSync(path.join(root, "BrowserExtension/popup.js"), "utf8");
const backgroundSource = fs.readFileSync(path.join(root, "BrowserExtension/shared/background-core.js"), "utf8");

class FakeText {
  constructor(value, parentElement) {
    this.nodeType = 3;
    this.nodeValue = value;
    this.parentElement = parentElement;
  }
}

class Element {
  constructor(tagName, options = {}) {
    this.tagName = tagName.toUpperCase();
    this.attributes = new Map(Object.entries(options.attributes || {}));
    this.children = [];
    this.parentElement = null;
    this.isConnected = true;
    this.hidden = Boolean(options.hidden);
    this.style = { display: "block", visibility: "visible", opacity: "1", clip: "auto", clipPath: "none",
      overflow: "visible", ...(options.style || {}) };
    const rect = options.rect || { left: 0, top: 0, width: 100, height: 20 };
    const left = Number(rect.left || 0);
    const top = Number(rect.top || 0);
    const width = Number(rect.width || 0);
    const height = Number(rect.height || 0);
    this.rect = { ...rect, left, top, width, height,
      right: Number(rect.right ?? left + width), bottom: Number(rect.bottom ?? top + height) };
    this.clientLeft = options.clientLeft ?? 0;
    this.clientTop = options.clientTop ?? 0;
    this.clientWidth = options.clientWidth ?? width;
    this.clientHeight = options.clientHeight ?? height;
    this.value = options.value || "";
    this.disabled = Boolean(options.disabled);
    this.events = [];
  }

  append(child) {
    if (typeof child === "string") child = new FakeText(child, this);
    else child.parentElement = this;
    this.children.push(child);
    return child;
  }

  getAttribute(name) { return this.attributes.has(name) ? this.attributes.get(name) : null; }
  hasAttribute(name) { return this.attributes.has(name); }
  getBoundingClientRect() { return this.rect; }
  dispatchEvent(event) { this.events.push(event.type); return true; }
  click() { this.clicked = true; }
  scrollIntoView() { this.scrolledIntoView = true; }

  get isContentEditable() {
    const value = this.getAttribute("contenteditable");
    if (value !== null) {
      const normalized = value.toLowerCase();
      if (normalized === "" || normalized === "true" || normalized === "plaintext-only") return true;
      if (normalized === "false") return false;
    }
    return Boolean(this.parentElement?.isContentEditable);
  }

  matches(selector) {
    return selector.split(",").some(raw => {
      const item = raw.trim();
      if (item === "[role]") return this.hasAttribute("role");
      if (item === "[contenteditable]") return this.hasAttribute("contenteditable");
      if (item.startsWith("[role=")) return this.getAttribute("role") === item.match(/\[role=["']?(.*?)["']?\]/)?.[1];
      if (item === ":disabled") {
        return ["BUTTON", "FIELDSET", "INPUT", "OPTGROUP", "OPTION", "SELECT", "TEXTAREA"].includes(this.tagName) &&
          (this.disabled || this.hasAttribute("disabled"));
      }
      if (item === "input[type=button]") return this.tagName === "INPUT" && this.type === "button";
      if (item === "input[type=submit]") return this.tagName === "INPUT" && this.type === "submit";
      if (item === "input[type=reset]") return this.tagName === "INPUT" && this.type === "reset";
      return this.tagName.toLowerCase() === item.toLowerCase();
    });
  }

  get innerText() {
    return this.children.map(child => child instanceof FakeText ? child.nodeValue : child.innerText).join("");
  }

  get textContent() {
    return this.children.map(child => child instanceof FakeText ? child.nodeValue : child.textContent).join("");
  }

  set textContent(value) {
    this.children = [];
    const text = String(value ?? "");
    if (text) this.append(text);
  }
}

class HTMLInputElement extends Element {
  constructor(options = {}) {
    super("input", options);
    this.type = options.type || "text";
    this.files = options.files || [];
  }
  get value() { return this._value || ""; }
  set value(value) { this._value = value; }
}
class HTMLTextAreaElement extends Element {
  constructor(options = {}) { super("textarea", options); }
  get value() { return this._value || ""; }
  set value(value) { this._value = value; }
}
class HTMLSelectElement extends Element {
  constructor(options = {}) { super("select", options); this.options = options.options || []; }
}
class HTMLButtonElement extends Element {
  constructor(options = {}) { super("button", options); this.type = options.type || "submit"; }
}
class HTMLAnchorElement extends Element {
  constructor(options = {}) { super("a", options); this.href = options.href || "https://example.test/"; }
}

class FakeMutationObserver {
  constructor(callback) { this.callback = callback; }
  observe() { this.observing = true; }
  trigger() { if (this.observing) this.callback([]); }
}

function descendants(rootElement) {
  const result = [];
  const visit = element => {
    for (const child of element.children) {
      if (!(child instanceof FakeText)) {
        result.push(child);
        visit(child);
      }
    }
  };
  visit(rootElement);
  return result;
}

function makeDOMAgent(elements, viewport = { width: 1000, height: 1000 }, options = {}) {
  const body = new Element("body");
  for (const element of elements) body.append(element);
  let listener;
  const document = {
    body,
    querySelectorAll(selector) {
      const selectors = selector.split(",").map(value => value.trim());
      return descendants(body).filter(element => selectors.some(item => element.matches(item)));
    },
    createTreeWalker(rootElement) {
      const nodes = [];
      const visit = element => {
        for (const child of element.children) {
          if (child instanceof FakeText) nodes.push(child); else visit(child);
        }
      };
      visit(rootElement);
      let index = 0;
      return { nextNode: () => nodes[index++] || null };
    }
  };
  const runtime = { onMessage: { addListener: value => { listener = value; } } };
  let tokenCounter = 0;
  let randomCounter = 0;
  let now = 1_000_000;
  let observer;
  const location = { origin: "https://example.test", href: "https://example.test/page" };
  class FakeDate extends Date { static now() { return now; } }
  const computedStyle = element => {
    const style = { ...element.style };
    if (!Object.hasOwn(style, "color")) {
      let ancestor = element.parentElement;
      while (ancestor && !Object.hasOwn(ancestor.style, "color")) ancestor = ancestor.parentElement;
      style.color = ancestor ? ancestor.style.color : "rgb(0, 0, 0)";
    }
    return style;
  };
  const context = {
    Element, HTMLInputElement, HTMLTextAreaElement, HTMLSelectElement, HTMLButtonElement, HTMLAnchorElement,
    NodeFilter: { SHOW_TEXT: 4 }, document, getComputedStyle: computedStyle,
    innerWidth: viewport.width, innerHeight: viewport.height,
    location,
    crypto: options.crypto === false ? undefined : {
      randomUUID: () => `doc-fixture-token-${++tokenCounter}`,
      getRandomValues: bytes => {
        randomCounter += 1;
        for (let index = 0; index < bytes.length; index += 1) bytes[index] = (randomCounter + index) & 0xff;
        return bytes;
      }
    },
    MutationObserver: options.mutationTracking === false ? undefined : class extends FakeMutationObserver {
      constructor(callback) { super(callback); observer = this; }
    },
    browser: { runtime }, Map, Math, String, Number, Boolean, Promise, JSON, Set, RegExp, Event, Date: FakeDate
  };
  vm.runInNewContext(domAgentSource, context, { filename: "dom-agent.js" });
  return { listener, getListener: () => listener,
    triggerMutation() { observer?.trigger(); },
    changeURL(url) { location.href = url; },
    advanceClock(milliseconds) { now += milliseconds; } };
}

function paragraph(text, options = {}) {
  const element = new Element(options.tag || "p", options);
  element.append(text);
  return element;
}

async function testDOMContentBoundaries() {
  const editable = new Element("div", { attributes: { contenteditable: "true", role: "textbox" } });
  editable.append("private draft text");
  const ariaTextbox = new Element("div", { attributes: { role: "textbox", tabindex: "0" } });
  ariaTextbox.append(paragraph("ARIA textbox draft"));
  const ariaSearchbox = new Element("div", { attributes: { role: "searchbox", tabindex: "0" } });
  ariaSearchbox.append(paragraph("ARIA searchbox draft"));
  const ariaCombobox = new Element("div", { attributes: { role: "combobox", tabindex: "0" } });
  ariaCombobox.append(paragraph("ARIA combobox draft"));
  const hiddenParent = new Element("section", { style: { display: "none" } });
  hiddenParent.append(paragraph("hidden ancestor text"));
  const ariaHiddenParent = new Element("section", { attributes: { "aria-hidden": "true" } });
  ariaHiddenParent.append(paragraph("aria hidden text"));
  const button = new HTMLButtonElement();
  button.append("Save");
  const buttonDraft = new Element("span", { attributes: { contenteditable: "plaintext-only" } });
  buttonDraft.append("button draft secret");
  button.append(buttonDraft);
  const ariaButton = new Element("div", { attributes: { role: "button" } });
  ariaButton.append("Open");
  const nestedSearchbox = new Element("div", { attributes: { role: "searchbox", tabindex: "0" } });
  nestedSearchbox.append(paragraph("nested search draft"));
  ariaButton.append(nestedSearchbox);
  const input = new HTMLInputElement({ value: "form value secret", attributes: { role: "textbox", placeholder: "Email" } });
  const textarea = new HTMLTextAreaElement({ value: "live textarea secret", attributes: { role: "textbox", placeholder: "Message" } });
  textarea.append("textarea default secret");
  const nativeSpinbutton = new HTMLInputElement({ type: "number", value: "native spinbutton value secret",
    attributes: { role: "spinbutton", placeholder: "Amount" } });
  const customSpinbutton = new Element("div", { attributes: { role: "spinbutton", "aria-valuenow": "314" } });
  customSpinbutton.append("sensitive spinbutton value 314 secret");
  customSpinbutton.append(paragraph("custom spinbutton value secret"));
  const customSlider = new Element("div", { attributes: { role: "slider", "aria-valuenow": "77" } });
  customSlider.append("sensitive slider value secret");
  const customProgressbar = new Element("div", { attributes: { role: "progressbar", "aria-valuenow": "62" } });
  customProgressbar.append("sensitive progressbar value secret");
  customSpinbutton.append(nativeSpinbutton);
  const overflowButton = new HTMLButtonElement({ style: { overflow: "hidden" } });
  overflowButton.append("Overflow action");
  const select = new HTMLSelectElement();
  select.append("select option secret");
  const nestedCombobox = new Element("div", { attributes: { role: "combobox" } });
  const nestedInput = new HTMLInputElement({ value: "nested input value secret",
    attributes: { role: "searchbox", placeholder: "Search" } });
  const nestedTextarea = new HTMLTextAreaElement({ value: "nested textarea value secret",
    attributes: { role: "textbox", placeholder: "Nested notes" } });
  const nestedSelect = new HTMLSelectElement({ value: "nested select value secret",
    options: [{ value: "basic", text: "Basic" }, { value: "advanced", text: "Advanced" }],
    attributes: { "aria-label": "Nested mode" } });
  nestedCombobox.append(nestedInput);
  nestedCombobox.append(nestedTextarea);
  nestedCombobox.append(nestedSelect);
  nestedCombobox.append(paragraph("nested combobox body draft"));
  const script = new Element("script"); script.append("script secret");
  const style = new Element("style"); style.append("style secret");
  const template = new Element("template"); template.append("template secret");
  const hiddenSpan = new Element("span", { style: { visibility: "hidden" } }); hiddenSpan.append("invisible descendant");
  const mixedParagraph = paragraph("visible paragraph"); mixedParagraph.append(hiddenSpan);
  const transparentParagraph = paragraph("transparent color secret", { style: { color: "rgba(0, 0, 0, 0)" } });
  const transparentParent = new Element("div", { style: { color: "transparent" } });
  const inheritedTransparent = paragraph("inherited transparent secret");
  const opaqueOverride = new Element("span", { style: { color: "rgb(0, 0, 0)" } });
  opaqueOverride.append("visible opaque child text");
  const mixedColorParagraph = paragraph("");
  mixedColorParagraph.append(inheritedTransparent);
  mixedColorParagraph.append(opaqueOverride);
  transparentParent.append(mixedColorParagraph);
  const heading = paragraph("Visible title", { tag: "h1" });
  const list = new Element("ul"); list.append(paragraph("Visible list entry", { tag: "li" }));
  const table = new Element("table");
  const row = new Element("tr"); row.append(paragraph("Visible table cell", { tag: "td" })); table.append(row);
  const longParagraph = paragraph("L".repeat(500));
  const overflowParent = new Element("div", { style: { overflow: "hidden" },
    rect: { left: 0, top: 0, width: 100, height: 100 } });
  overflowParent.append(paragraph("visible inside overflow container", { rect: { left: 10, top: 10, width: 60, height: 20 } }));
  overflowParent.append(paragraph("fully overflow clipped secret", { rect: { left: 120, top: 10, width: 50, height: 20 } }));
  overflowParent.append(paragraph("partly overflow clipped secret", { rect: { left: 80, top: 10, width: 40, height: 20 } }));
  const clipRect = paragraph("clip rect secret", { style: { clip: "rect(0px, 0px, 0px, 0px)" } });
  const clipPath = paragraph("clip path secret", { style: { clipPath: "inset(100%)" } });
  const viewportOutside = paragraph("viewport outside secret", { rect: { left: 1010, top: 30, width: 40, height: 20 } });
  const viewportPartlyOutside = paragraph("viewport partly outside secret", { rect: { left: 990, top: 30, width: 30, height: 20 } });
  const viewportEdge = paragraph("visible at viewport edge", { rect: { left: 980, top: 30, width: 20, height: 20 } });
  const offscreenLink = new HTMLAnchorElement({ attributes: { "aria-label": "offscreen aria label secret" },
    rect: { left: 1050, top: 40, width: 100, height: 20 } });
  offscreenLink.append("offscreen link text secret");
  const offscreenButton = new HTMLButtonElement({ attributes: { title: "offscreen title secret" },
    rect: { left: 1050, top: 70, width: 100, height: 20 } });
  offscreenButton.append("offscreen button text secret");
  const offscreenInput = new HTMLInputElement({ value: "offscreen form value secret",
    attributes: { role: "textbox", placeholder: "offscreen placeholder secret" },
    rect: { left: 1050, top: 100, width: 100, height: 20 } });
  const offscreenAltControl = new Element("div", { attributes: { role: "button", alt: "offscreen alt secret" },
    rect: { left: 1050, top: 130, width: 100, height: 20 } });
  const manyParagraphs = Array.from({ length: 45 }, (_, index) => paragraph(`entry-${index}`));

  const dom = makeDOMAgent([heading, mixedParagraph, transparentParagraph, transparentParent, list, table, editable,
    hiddenParent, ariaHiddenParent, ariaTextbox, ariaSearchbox, ariaCombobox, button, ariaButton, input, textarea,
    customSpinbutton, customSlider, customProgressbar,
    overflowButton, select, nestedCombobox, offscreenLink, offscreenButton, offscreenInput, offscreenAltControl,
    script, style, template, longParagraph, overflowParent, clipRect, clipPath,
    viewportOutside, viewportPartlyOutside, viewportEdge, ...manyParagraphs]);
  const result = await dom.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  const text = result.content.map(item => item.text).join("\n");
  const serialized = JSON.stringify(result);
  assert.match(text, /Visible title/);
  assert.match(text, /visible paragraph/);
  assert.match(text, /Visible list entry/);
  assert.match(text, /Visible table cell/);
  assert.match(text, /visible inside overflow container/);
  assert.match(text, /visible opaque child text/);
  assert.match(text, /visible at viewport edge/);
  for (const secret of ["private draft", "ARIA textbox draft", "ARIA searchbox draft", "ARIA combobox draft", "nested search draft",
    "hidden ancestor", "aria hidden", "button draft", "form value", "textarea default", "live textarea", "select option",
    "nested input value", "nested textarea value", "nested select value", "nested combobox body draft",
    "native spinbutton value", "sensitive spinbutton value", "custom spinbutton value",
    "sensitive slider value", "sensitive progressbar value",
    "offscreen aria label", "offscreen link text", "offscreen title", "offscreen button text",
    "offscreen placeholder", "offscreen form value", "offscreen alt",
    "script secret", "style secret", "template secret", "invisible descendant", "fully overflow clipped", "partly overflow clipped",
    "clip rect secret", "clip path secret", "viewport outside secret", "viewport partly outside secret",
    "transparent color secret", "inherited transparent secret"]) {
    assert.equal(text.includes(secret), false, `leaked ${secret}`);
    assert.equal(serialized.includes(secret), false, `snapshot label leaked ${secret}`);
  }
  assert.equal(result.content.length, 40);
  assert.equal(result.content_truncated, true);
  assert.ok(result.content.every(item => item.text.length <= 400));
  assert.ok(result.content.every(item => ["heading", "paragraph", "list_item", "table_cell"].includes(item.type)));
  const buttonItem = result.items.find(item => item.tag === "button");
  assert.equal(buttonItem?.text, "Save");
  assert.equal(result.items.find(item => item.role === "button" && item.tag === "div")?.text, "Open");
  const inputItem = result.items.find(item => item.tag === "input");
  assert.equal(inputItem?.role, "textbox");
  assert.equal(inputItem?.text, "Email");
  const textareaItem = result.items.find(item => item.tag === "textarea");
  assert.equal(textareaItem?.role, "textbox");
  assert.equal(textareaItem?.text, "Message");
  assert.equal(result.items.some(item => item.tag === "div" && item.role === "combobox"), false);
  const nestedInputItem = result.items.find(item => item.tag === "input" && item.text === "Search");
  assert.equal(nestedInputItem?.role, "searchbox");
  assert.ok(nestedInputItem?.ref);
  const nestedTextareaItem = result.items.find(item => item.tag === "textarea" && item.text === "Nested notes");
  assert.ok(nestedTextareaItem?.ref);
  const nestedSelectItem = result.items.find(item => item.tag === "select" && item.text === "Nested mode");
  assert.ok(nestedSelectItem?.ref);
  const nativeSpinbuttonItem = result.items.find(item => item.tag === "input" && item.text === "Amount");
  assert.equal(nativeSpinbuttonItem?.role, "spinbutton");
  assert.ok(nativeSpinbuttonItem?.ref);
  const fillResult = await dom.getListener()({ command: "action", ref: inputItem.ref, action: "fill_text", text: "new input value" });
  assert.equal(fillResult.delivered, true, JSON.stringify(fillResult));
  assert.equal(fillResult.verified, true);
  const nestedInputFill = await dom.getListener()({ command: "action", ref: nestedInputItem.ref, action: "fill_text", text: "new nested input" });
  assert.equal(nestedInputFill.delivered, true, JSON.stringify(nestedInputFill));
  assert.equal(nestedInputFill.verified, true);
  const nestedTextareaFill = await dom.getListener()({ command: "action", ref: nestedTextareaItem.ref, action: "fill_text", text: "new nested notes" });
  assert.equal(nestedTextareaFill.delivered, true, JSON.stringify(nestedTextareaFill));
  assert.equal(nestedTextareaFill.verified, true);
  const nestedSelectChange = await dom.getListener()({ command: "action", ref: nestedSelectItem.ref,
    action: "select_option", text: "Advanced" });
  assert.equal(nestedSelectChange.delivered, true, JSON.stringify(nestedSelectChange));
  assert.equal(nestedSelectChange.verified, true);
  const nativeSpinbuttonFill = await dom.getListener()({ command: "action", ref: nativeSpinbuttonItem.ref,
    action: "fill_text", text: "42" });
  assert.equal(nativeSpinbuttonFill.delivered, true, JSON.stringify(nativeSpinbuttonFill));
  assert.equal(nativeSpinbuttonFill.verified, true);
  const offscreenLinkItem = result.items.find(item => item.tag === "a" && item.text === "");
  assert.ok(offscreenLinkItem?.ref);
  const offscreenInputItem = result.items.find(item => item.tag === "input" && item.text === "");
  assert.ok(offscreenInputItem?.ref);
  const offscreenAltItem = result.items.find(item => item.tag === "div" && item.role === "button" && item.text === "");
  assert.ok(offscreenAltItem?.ref);
  const scrollLinkResult = await dom.getListener()({ command: "action", ref: offscreenLinkItem.ref, action: "scroll_into_view" });
  assert.equal(scrollLinkResult.delivered, true);
  assert.equal(scrollLinkResult.verified, true);
  assert.equal(offscreenLink.scrolledIntoView, true);
  const overflowButtonItem = result.items.find(item => item.tag === "button" && item.text === "");
  assert.ok(overflowButtonItem?.ref);
  const overflowClickResult = await dom.getListener()({ command: "action", ref: overflowButtonItem.ref, action: "click" });
  assert.equal(overflowClickResult.delivered, true);
  assert.equal(result.document_identity.origin, "https://example.test");

  const textCapDOM = makeDOMAgent(Array.from({ length: 25 }, (_, index) => paragraph(`${index}:` + "x".repeat(500))));
  const capped = await textCapDOM.getListener()({ command: "snapshot", max_items: 1, include_content: true });
  assert.equal(capped.content_truncated, true);
  assert.ok(capped.content.reduce((total, item) => total + item.text.length, 0) <= 6000);
  assert.ok(capped.content.every(item => item.text.length <= 400));
  assert.match(capped.next_content_cursor, /^bcp-[0-9a-f]{48}$/);
  const afterCappedItems = await textCapDOM.getListener()({ command: "snapshot", max_items: 1, include_content: true,
    content_cursor: capped.next_content_cursor });
  assert.equal(afterCappedItems.content.length, 10);
  assert.equal(afterCappedItems.content_truncated, true);
  assert.equal(Object.hasOwn(afterCappedItems, "next_content_cursor"), false);

  const budgetExhaustedBeforeCandidateLimit = makeDOMAgent([
    ...Array.from({ length: 7 }, () => paragraph(" ".repeat(8192))),
    ...Array.from({ length: 503 }, (_, index) => paragraph(`after-budget-${index}`))
  ]);
  const budgetExhaustedPage = await budgetExhaustedBeforeCandidateLimit.getListener()({
    command: "snapshot", max_items: 1, include_content: true
  });
  assert.equal(budgetExhaustedPage.content_truncated, true);
  assert.equal(budgetExhaustedPage.content.length, 0);
  assert.equal(Object.hasOwn(budgetExhaustedPage, "next_content_cursor"), false);

  const nodeScanLimitBeforeCandidateLimit = makeDOMAgent([
    paragraph(" ".repeat(100_000)),
    ...Array.from({ length: 503 }, () => paragraph(" ".repeat(8192)))
  ]);
  const nodeScanLimitPage = await nodeScanLimitBeforeCandidateLimit.getListener()({
    command: "snapshot", max_items: 1, include_content: true
  });
  assert.equal(nodeScanLimitPage.content_truncated, true);
  assert.equal(nodeScanLimitPage.content.length, 0);
  assert.equal(Object.hasOwn(nodeScanLimitPage, "next_content_cursor"), false);

  const oversizedText = paragraph(" ".repeat(100000));
  const pressured = makeDOMAgent([oversizedText, paragraph("after oversized whitespace"),
    ...Array.from({ length: 10 }, () => paragraph(" ".repeat(6000)))]);
  const pressuredResult = await pressured.getListener()({ command: "snapshot", max_items: 1, include_content: true });
  assert.equal(pressuredResult.content_truncated, true);
  assert.match(pressuredResult.content[0]?.text || "", /after oversized whitespace/);
  const requestBudgetDOM = makeDOMAgent(Array.from({ length: 10 }, () => paragraph(" ".repeat(6000))));
  const requestBudgetResult = await requestBudgetDOM.getListener()({ command: "snapshot", max_items: 1, include_content: true });
  assert.equal(requestBudgetResult.content.length, 0);
  assert.equal(requestBudgetResult.content_truncated, true);

  const deepRoot = new Element("div");
  let deepParent = deepRoot;
  for (let depth = 0; depth < 1500; depth += 1) {
    const child = new Element("div");
    deepParent.append(child);
    deepParent = child;
  }
  deepParent.append(paragraph("deep DOM content withheld"));
  const deepResult = await makeDOMAgent([deepRoot]).getListener()({ command: "snapshot", max_items: 1, include_content: true });
  assert.equal(deepResult.content.length, 0);
  assert.equal(deepResult.content_truncated, true);
  assert.equal(deepResult.truncated, true);
  assert.equal(JSON.stringify(deepResult).includes("deep DOM content withheld"), false);

  const legacy = await dom.getListener()({ command: "snapshot", max_items: 10 });
  assert.equal(Object.hasOwn(legacy, "content"), false);
  assert.equal(Object.hasOwn(legacy, "document_identity"), false);
}

async function testFileInputClickUsesVisualHandoffWithoutReadingOrDispatchingFileData() {
  const privatePath = "/Users/test/BROWSER_FILE_PATH_SENTINEL.txt";
  const privateName = "BROWSER_FILE_NAME_SENTINEL.txt";
  const privateBytes = "BROWSER_FILE_BYTES_SENTINEL";
  const fileListReads = [];
  const fileObjectReads = [];
  const secretFile = new Proxy({
    name: privateName,
    path: privatePath,
    type: "application/x-browser-file-secret",
    size: privateBytes.length,
    bytes: privateBytes
  }, {
    get(target, property, receiver) {
      fileObjectReads.push(String(property));
      return Reflect.get(target, property, receiver);
    },
    ownKeys(target) {
      fileObjectReads.push("ownKeys");
      return Reflect.ownKeys(target);
    }
  });
  const selectedFileList = new Proxy({ length: 1, 0: secretFile }, {
    get(target, property, receiver) {
      fileListReads.push(String(property));
      return Reflect.get(target, property, receiver);
    },
    ownKeys(target) {
      fileListReads.push("ownKeys");
      return Reflect.ownKeys(target);
    }
  });
  const fileInput = new HTMLInputElement({ type: "file", value: privatePath,
    attributes: { "aria-label": "Choose a test file" }, files: selectedFileList });
  let filesPropertyReads = 0;
  Object.defineProperty(fileInput, "files", {
    get() { filesPropertyReads += 1; return selectedFileList; }
  });
  const emptyFileInput = new HTMLInputElement({ type: "file",
    attributes: { "aria-label": "Choose an empty file list" }, files: { length: 0 } });
  const textInput = new HTMLInputElement({ type: "text",
    attributes: { "aria-label": "Ordinary text input" } });
  Object.defineProperty(textInput, "files", {
    get() { throw new Error("non-file inputs must not expose file selection state"); }
  });
  const dom = makeDOMAgent([fileInput, emptyFileInput, textInput]);
  const snapshot = await dom.getListener()({ command: "snapshot", max_items: 10 });
  const item = snapshot.items.find(candidate => candidate.type === "file");
  const emptyItem = snapshot.items.find(candidate => candidate.text === "Choose an empty file list");
  const textItem = snapshot.items.find(candidate => candidate.text === "Ordinary text input");
  assert.equal(item?.tag, "input");
  assert.equal(item?.type, "file");
  assert.equal(item?.file_selected, true);
  assert.equal(typeof item?.file_selected, "boolean");
  assert.deepEqual(Object.keys(item).sort(), ["disabled", "file_selected", "ref", "role", "tag", "text", "type"]);
  assert.equal(emptyItem?.file_selected, false);
  assert.equal(typeof emptyItem?.file_selected, "boolean");
  assert.ok(textItem);
  assert.equal(Object.hasOwn(textItem, "file_selected"), false);
  assert.ok(item?.ref);
  assert.equal(filesPropertyReads, 1);
  assert.deepEqual(fileListReads, ["length"], "snapshot may read only the list's length");
  assert.deepEqual(fileObjectReads, [], "snapshot must not inspect a File object");
  for (const sentinel of [privatePath, privateName, privateBytes]) {
    assert.equal(JSON.stringify(snapshot).includes(sentinel), false, `snapshot exposed ${sentinel}`);
  }
  for (const field of ["file_count", "files_count", "files", "filename", "path", "mime_type", "size", "bytes"]) {
    assert.equal(Object.hasOwn(item, field), false, `snapshot exposed ${field}`);
  }

  const result = await dom.getListener()({ command: "action", ref: item.ref, action: "click" });
  assert.equal(result.delivered, false);
  assert.equal(result.outcome_unknown, false);
  assert.equal(result.verified, false);
  assert.equal(Object.hasOwn(result, "user_action_required"), false);
  assert.equal(result.fallback, "computer_use_visual");
  assert.match(result.message, /fresh mac_computer_use screenshot/);
  assert.match(result.message, /native file chooser/);
  assert.match(result.message, /user-designated file/);
  assert.match(result.message, /does not select or upload files/);
  assert.equal(Boolean(fileInput.clicked), false, "file input click must not dispatch");
  assert.deepEqual(fileInput.events, [], "file input click must not dispatch DOM events");
  for (const sentinel of [privatePath, privateName, privateBytes]) {
    assert.equal(JSON.stringify(result).includes(sentinel), false, `action result exposed ${sentinel}`);
  }
}

async function testCheckboxActionsClickLikeAPerson() {
  // React keeps its own state and reacts only to click; setting `checked` from script would go unnoticed.
  const makeCheckbox = (label, keepsState) => {
    const box = new HTMLInputElement({ type: "checkbox", attributes: { "aria-label": label } });
    box.checked = false;
    box.clicks = 0;
    box.click = () => { box.clicks += 1; if (keepsState) box.checked = !box.checked; };
    return box;
  };
  const agree = makeCheckbox("Agree", true);
  const refusing = makeCheckbox("Refusing", false);
  const dom = makeDOMAgent([agree, refusing]);
  const { items } = await dom.getListener()({ command: "snapshot", max_items: 10 });
  const act = (label, action) => dom.getListener()({ command: "action", action,
    ref: items.find(item => item.text === label).ref });
  assert.equal((await act("Agree", "check")).verified, true);
  assert.deepEqual([agree.checked, agree.clicks], [true, 1]);
  assert.equal((await act("Agree", "check")).verified, true);
  assert.equal(agree.clicks, 1, "a box already in the requested state must not be clicked");
  assert.equal((await act("Agree", "uncheck")).verified, true);
  assert.deepEqual([agree.checked, agree.clicks], [false, 2]);
  const refused = await act("Refusing", "check");
  assert.deepEqual([refused.delivered, refused.verified, refusing.clicks], [true, false, 1]);
}

async function testContentEditableEditingHosts() {
  const trueDraft = "CONTENTEDITABLE_TRUE_DRAFT_SENTINEL";
  const plainDraft = "CONTENTEDITABLE_PLAINTEXT_DRAFT_SENTINEL";
  const trueReplacement = "CONTENTEDITABLE_TRUE_REPLACEMENT_SENTINEL";
  const plainReplacement = "CONTENTEDITABLE_PLAINTEXT_REPLACEMENT_SENTINEL";
  const trueEditor = new Element("div", { attributes: {
    contenteditable: "true", "aria-label": "External rich editor name"
  } });
  trueEditor.append(trueDraft);
  const plainEditor = new Element("div", { attributes: {
    contenteditable: "plaintext-only", title: "External plain editor name"
  } });
  plainEditor.append(plainDraft);
  const unlabelledEditor = new Element("div", { attributes: { contenteditable: "true" } });
  unlabelledEditor.append("UNLABELLED_EDITOR_DRAFT_SENTINEL");
  const disabledEditor = new Element("div", { attributes: {
    contenteditable: "true", "aria-label": "Disabled editor", disabled: ""
  } });
  disabledEditor.append("DISABLED_EDITOR_DRAFT_SENTINEL");
  const ariaDisabledEditor = new Element("div", { attributes: {
    contenteditable: "true", "aria-label": "ARIA disabled editor", "aria-disabled": "true"
  } });
  ariaDisabledEditor.append("ARIA_DISABLED_EDITOR_DRAFT_SENTINEL");
  const readOnlyEditor = new Element("div", { attributes: {
    contenteditable: "plaintext-only", "aria-label": "Read only editor", "aria-readonly": "true"
  } });
  readOnlyEditor.append("READONLY_EDITOR_DRAFT_SENTINEL");
  const errorEditor = new Element("div", { attributes: {
    contenteditable: "true", "aria-label": "Error editor"
  } });
  errorEditor.append("ERROR_EDITOR_DRAFT_SENTINEL");
  Object.defineProperty(errorEditor, "textContent", {
    configurable: true,
    set() { throw new Error("ERROR_EDITOR_EXCEPTION_SENTINEL"); }
  });
  const unsupportedEditor = new Element("div", { attributes: {
    contenteditable: "events", "aria-label": "Unsupported editor"
  } });
  unsupportedEditor.append("UNSUPPORTED_EDITOR_DRAFT_SENTINEL");
  const falseContentEditableButton = new HTMLButtonElement({ attributes: {
    contenteditable: "false", "aria-label": "Ordinary false-contenteditable button"
  } });
  const outerEditor = new Element("div", { attributes: {
    contenteditable: "true", "aria-label": "Outer editor"
  } });
  outerEditor.append("OUTER_EDITOR_DRAFT_SENTINEL");
  const inheritedDescendant = new Element("div", { attributes: {
    role: "textbox", "aria-label": "Inherited descendant"
  } });
  inheritedDescendant.append("INHERITED_EDITOR_DRAFT_SENTINEL");
  outerEditor.append(inheritedDescendant);
  const nestedEditor = new Element("div", { attributes: {
    contenteditable: "plaintext-only", "aria-label": "Nested editor"
  } });
  nestedEditor.append("NESTED_EDITOR_DRAFT_SENTINEL");
  outerEditor.append(nestedEditor);

  const dom = makeDOMAgent([
    trueEditor, plainEditor, unlabelledEditor, disabledEditor, ariaDisabledEditor,
    readOnlyEditor, errorEditor, unsupportedEditor, falseContentEditableButton, outerEditor
  ]);
  const snapshot = await dom.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  const serializedSnapshot = JSON.stringify(snapshot);
  const itemFor = name => snapshot.items.find(item => item.text === name);
  const trueItem = itemFor("External rich editor name");
  const plainItem = itemFor("External plain editor name");

  assert.equal(snapshot.content.length, 0);
  assert.equal(trueItem?.role, "textbox");
  assert.equal(plainItem?.role, "textbox");
  assert.ok(trueItem?.ref);
  assert.ok(plainItem?.ref);
  assert.ok(itemFor("Disabled editor")?.ref);
  assert.ok(itemFor("ARIA disabled editor")?.ref);
  assert.ok(itemFor("Read only editor")?.ref);
  assert.ok(itemFor("Error editor")?.ref);
  assert.ok(itemFor("Outer editor")?.ref);
  assert.ok(itemFor("Ordinary false-contenteditable button")?.ref,
    "contenteditable=false must preserve ordinary control discovery");
  for (const name of ["", "UNLABELLED_EDITOR_DRAFT_SENTINEL", "Unsupported editor", "Nested editor",
    "Inherited descendant"]) assert.equal(Boolean(itemFor(name)), false, `unexpected item ${name}`);
  for (const secret of [trueDraft, plainDraft, "UNLABELLED_EDITOR_DRAFT_SENTINEL",
    "DISABLED_EDITOR_DRAFT_SENTINEL", "ARIA_DISABLED_EDITOR_DRAFT_SENTINEL",
    "READONLY_EDITOR_DRAFT_SENTINEL", "ERROR_EDITOR_DRAFT_SENTINEL", "ERROR_EDITOR_EXCEPTION_SENTINEL",
    "UNSUPPORTED_EDITOR_DRAFT_SENTINEL",
    "OUTER_EDITOR_DRAFT_SENTINEL", "INHERITED_EDITOR_DRAFT_SENTINEL", "NESTED_EDITOR_DRAFT_SENTINEL"]) {
    assert.equal(serializedSnapshot.includes(secret), false, `snapshot leaked ${secret}`);
  }

  // Changes to draft contents do not participate in the saved ref fingerprint.
  trueEditor.textContent = "MUTATED_DRAFT_BEFORE_ACTION_SENTINEL";
  const trueResponse = await dom.getListener()({ command: "action", ref: trueItem.ref,
    action: "fill_text", text: trueReplacement });
  assert.deepEqual({ delivered: trueResponse.delivered, verified: trueResponse.verified },
    { delivered: true, verified: true });
  assert.deepEqual(trueEditor.events, ["input", "change"]);
  assert.equal(trueEditor.textContent, trueReplacement);
  const plainResponse = await dom.getListener()({ command: "action", ref: plainItem.ref,
    action: "fill_text", text: plainReplacement });
  assert.deepEqual({ delivered: plainResponse.delivered, verified: plainResponse.verified },
    { delivered: true, verified: true });
  assert.deepEqual(plainEditor.events, ["input", "change"]);
  assert.equal(plainEditor.textContent, plainReplacement);
  const serializedResponses = JSON.stringify([trueResponse, plainResponse]);
  for (const secret of [trueDraft, plainDraft, "MUTATED_DRAFT_BEFORE_ACTION_SENTINEL",
    trueReplacement, plainReplacement]) {
    assert.equal(serializedResponses.includes(secret), false, `action response leaked ${secret}`);
  }

  for (const item of [itemFor("Disabled editor"), itemFor("ARIA disabled editor"), itemFor("Read only editor")]) {
    assert.ok(item?.ref);
    const response = await dom.getListener()({ command: "action", ref: item.ref,
      action: "fill_text", text: "REJECTED_EDITOR_INPUT_SENTINEL" });
    assert.equal(response.delivered, false);
    assert.equal(response.verified, false);
    assert.equal(JSON.stringify(response).includes("REJECTED_EDITOR_INPUT_SENTINEL"), false);
  }
  const errorResponse = await dom.getListener()({ command: "action", ref: itemFor("Error editor").ref,
    action: "fill_text", text: "ERROR_ACTION_INPUT_SENTINEL" });
  assert.equal(errorResponse.delivered, null);
  assert.equal(errorResponse.verified, false);
  for (const secret of ["ERROR_EDITOR_DRAFT_SENTINEL", "ERROR_EDITOR_EXCEPTION_SENTINEL",
    "ERROR_ACTION_INPUT_SENTINEL"]) {
    assert.equal(JSON.stringify(errorResponse).includes(secret), false, `error response leaked ${secret}`);
  }

  await dom.getListener()({ command: "snapshot", max_items: 100 });
  const stale = await dom.getListener()({ command: "action", ref: plainItem.ref,
    action: "fill_text", text: "STALE_EDITOR_INPUT_SENTINEL" });
  assert.equal(stale.delivered, false);
  assert.equal(stale.verified, false);
  assert.match(stale.message, /stale/);
  assert.equal(JSON.stringify(stale).includes("STALE_EDITOR_INPUT_SENTINEL"), false);
}

async function testContentCursorPages() {
  const paragraphs = Array.from({ length: 95 }, (_, index) => paragraph(`cursor-item-${index}`));
  const dom = makeDOMAgent(paragraphs);
  const first = await dom.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  assert.equal(first.content.length, 40);
  assert.equal(first.content[0].text, "cursor-item-0");
  assert.equal(first.content[39].text, "cursor-item-39");
  assert.equal(first.content_truncated, true);
  assert.match(first.next_content_cursor, /^bcp-[0-9a-f]{48}$/);
  assert(!first.next_content_cursor.includes("cursor-item"));

  const second = await dom.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: first.next_content_cursor });
  assert.equal(second.content.length, 40);
  assert.equal(second.content[0].text, "cursor-item-40");
  assert.equal(second.content[39].text, "cursor-item-79");
  assert.match(second.next_content_cursor, /^bcp-[0-9a-f]{48}$/);

  const finalPage = await dom.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: second.next_content_cursor });
  assert.equal(finalPage.content.length, 15);
  assert.equal(finalPage.content[0].text, "cursor-item-80");
  assert.equal(finalPage.content[14].text, "cursor-item-94");
  assert.equal(Object.hasOwn(finalPage, "next_content_cursor"), false);
  assert.equal(finalPage.content_truncated, false);

  const replay = await dom.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: first.next_content_cursor });
  assert.equal(replay.content_cursor_error, true);
  assert.equal(Object.hasOwn(replay, "content"), false);

  const offsetDOM = makeDOMAgent([
    ...Array.from({ length: 15 }, () => paragraph("a".repeat(374))), paragraph("b".repeat(400)), paragraph("after-offset")
  ]);
  const offsetFirst = await offsetDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  assert.equal(offsetFirst.content.length, 16);
  assert.equal(offsetFirst.content[14].text.length, 374);
  assert.equal(offsetFirst.content[15].text, "b".repeat(390));
  assert.match(offsetFirst.next_content_cursor, /^bcp-[0-9a-f]{48}$/);
  const offsetFinal = await offsetDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: offsetFirst.next_content_cursor });
  assert.deepEqual(JSON.parse(JSON.stringify(offsetFinal.content)), [
    { type: "paragraph", text: "b".repeat(10) }, { type: "paragraph", text: "after-offset" }
  ]);
  assert.equal(Object.hasOwn(offsetFinal, "next_content_cursor"), false);

  const candidatesDOM = makeDOMAgent([
    ...Array.from({ length: 505 }, () => paragraph("")), paragraph("after-candidate-limit")
  ]);
  const candidateFirst = await candidatesDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  assert.equal(candidateFirst.content.length, 0);
  assert.equal(candidateFirst.content_truncated, true);
  assert.match(candidateFirst.next_content_cursor, /^bcp-[0-9a-f]{48}$/);
  const candidateFinal = await candidatesDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: candidateFirst.next_content_cursor });
  assert.equal(candidateFinal.content.length, 1);
  assert.equal(candidateFinal.content[0].text, "after-candidate-limit");
  assert.equal(Object.hasOwn(candidateFinal, "next_content_cursor"), false);

  const singleItemCap = makeDOMAgent([paragraph("z".repeat(500))]);
  const cappedItem = await singleItemCap.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  assert.equal(cappedItem.content[0].text.length, 400);
  assert.equal(cappedItem.content_truncated, true);
  assert.equal(Object.hasOwn(cappedItem, "next_content_cursor"), false);

  const expiredDOM = makeDOMAgent(Array.from({ length: 41 }, (_, index) => paragraph(`expire-${index}`)));
  const expiringPage = await expiredDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  expiredDOM.advanceClock(30_001);
  const expired = await expiredDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: expiringPage.next_content_cursor });
  assert.equal(expired.content_cursor_error, true);

  const mutationDOM = makeDOMAgent(Array.from({ length: 41 }, (_, index) => paragraph(`mutate-${index}`)));
  const mutationPage = await mutationDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  mutationDOM.triggerMutation();
  const mutated = await mutationDOM.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: mutationPage.next_content_cursor });
  assert.equal(mutated.content_cursor_error, true);

  const sameDocumentNavigation = makeDOMAgent(Array.from({ length: 41 }, (_, index) => paragraph(`spa-${index}`)));
  const spaPage = await sameDocumentNavigation.getListener()({ command: "snapshot", max_items: 100, include_content: true });
  sameDocumentNavigation.changeURL("https://example.test/changed-without-dom-mutation");
  const spaChanged = await sameDocumentNavigation.getListener()({ command: "snapshot", max_items: 100,
    include_content: true, content_cursor: spaPage.next_content_cursor });
  assert.equal(spaChanged.content_cursor_error, true);

  const otherDocument = makeDOMAgent(Array.from({ length: 41 }, (_, index) => paragraph(`other-${index}`)));
  const crossDocument = await otherDocument.getListener()({ command: "snapshot", max_items: 100, include_content: true,
    content_cursor: mutationPage.next_content_cursor });
  assert.equal(crossDocument.content_cursor_error, true);

  for (const unsupported of [
    makeDOMAgent(Array.from({ length: 41 }, (_, index) => paragraph(`observer-${index}`)), undefined,
      { mutationTracking: false }),
    makeDOMAgent(Array.from({ length: 41 }, (_, index) => paragraph(`crypto-${index}`)), undefined,
      { crypto: false })
  ]) {
    const page = await unsupported.getListener()({ command: "snapshot", max_items: 100, include_content: true });
    assert.equal(page.content.length, 40);
    assert.equal(page.content_truncated, true);
    assert.equal(Object.hasOwn(page, "next_content_cursor"), false);
  }

  const missingOptIn = await dom.getListener()({ command: "snapshot", max_items: 100,
    content_cursor: first.next_content_cursor });
  assert.equal(missingOptIn.content_cursor_error, true);
}

async function testUnicodeTruncation() {
  const itemBoundaries = makeDOMAgent([
    paragraph("a".repeat(398) + "😀"),
    paragraph("b".repeat(399) + "😀tail")
  ]);
  const itemResult = await itemBoundaries.getListener()({ command: "snapshot", max_items: 1, include_content: true });
  assert.equal(itemResult.content[0].text.length, 400);
  assert.ok(itemResult.content[0].text.endsWith("😀"));
  assert.equal(itemResult.content[1].text.length, 399);
  assert.equal(itemResult.content[1].text.endsWith("b"), true);
  assert.equal(itemResult.content_truncated, true);

  const totalBoundaryNodes = [
    ...Array.from({ length: 14 }, () => paragraph("x".repeat(400))),
    paragraph("z".repeat(399) + "😀"),
    paragraph("😀")
  ];
  const totalBoundaries = makeDOMAgent(totalBoundaryNodes);
  const totalResult = await totalBoundaries.getListener()({ command: "snapshot", max_items: 1, include_content: true });
  assert.equal(totalResult.content.reduce((sum, item) => sum + item.text.length, 0), 5999);
  assert.equal(totalResult.content.at(-1).text.length, 399);
  assert.equal(totalResult.content.at(-1).text.endsWith("😀"), false);
  assert.equal(totalResult.content_truncated, true);
  const json = JSON.stringify({ item_boundary: itemResult.content, total_boundary: totalResult.content });
  for (const value of [itemResult.content, totalResult.content].flatMap(items => items.map(item => item.text))) {
    for (let index = 0; index < value.length; index += 1) {
      const unit = value.charCodeAt(index);
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        assert.ok(index + 1 < value.length);
        const low = value.charCodeAt(index + 1);
        assert.ok(low >= 0xDC00 && low <= 0xDFFF);
        index += 1;
      } else assert.ok(unit < 0xDC00 || unit > 0xDFFF);
    }
  }
  return json;
}

async function testSnapshotRefsRemainStableAcrossScanBudget() {
  const paddedButtons = Array.from({ length: 4 }, () => {
    const button = new HTMLButtonElement();
    button.append("A".repeat(240) + " ".repeat(7952));
    return button;
  });
  const target = new HTMLButtonElement();
  const targetText = target.append("Target" + " ".repeat(8186));
  const dom = makeDOMAgent([...paddedButtons, target]);
  const snapshot = await dom.getListener()({ command: "snapshot", max_items: 100 });
  const targetItem = snapshot.items.find(item => item.text === "Target");
  assert.ok(targetItem?.ref, "the bounded target should retain an actionable ref");

  const unchanged = await dom.getListener()({ command: "action", ref: targetItem.ref, action: "click" });
  assert.equal(unchanged.delivered, true, JSON.stringify(unchanged));

  targetText.nodeValue = "Changed" + " ".repeat(8185);
  const changed = await dom.getListener()({ command: "action", ref: targetItem.ref, action: "click" });
  assert.equal(changed.delivered, false);
  assert.match(changed.message, /target changed/);
}

async function testSnapshotStopsBeforeUnrefableControl() {
  const buttons = Array.from({ length: 7 }, () => {
    const button = new HTMLButtonElement();
    button.append(" ".repeat(10000));
    return button;
  });
  const dom = makeDOMAgent(buttons);
  const result = await dom.getListener()({ command: "snapshot", max_items: 100 });
  assert.equal(result.items.length, 6);
  assert.ok(result.items.every(item => typeof item.ref === "string"));
  assert.equal(result.truncated, true);
}

function createBackgroundFixture({ authorized = true, authorizedOrigins = null, navigateAt = null,
  redirectURL = null, failNavigationUpdate = false, browserName = "chrome", downloadsPermission = false,
  downloadsAPI = true, failDownloadStart = false, failDownloadStorageRead = false,
  failDownloadStorageWrite = false, failDownloadSearch = false, pageAction = null, downloadNow = 1_000_000,
  tabURL = "https://example.test/page", rememberedOrigins = null, nativePermission = true, nativeAPI = true } = {}) {
  let reloads = 0;
  let runtimeListener;
  let nativeMessageListener;
  let scriptRuns = 0;
  let navigationUpdates = 0;
  let createdTabs = 0;
  let tabAPICalls = 0;
  let permissionAPICalls = 0;
  let downloadNowValue = downloadNow;
  let nextDownloadID = 100;
  let storedDownloadEntries = [];
  const downloadItems = new Map();
  const downloadCalls = [];
  const downloadSearches = [];
  const permissionChecks = new Map();
  const sitePattern = "https://example.test/*";
  const grantedOrigins = new Set(authorizedOrigins || (authorized ? [sitePattern] : []));
  const storedLocal = rememberedOrigins ? { maccontrolGrantedOriginsV1: rememberedOrigins }
    : { maccontrolGrantedOriginsV1: [...grantedOrigins].map(pattern => pattern.slice(0, -2)) };
  const permissionListeners = [];
  const tab = { id: 7, url: tabURL, title: "Example" };
  const otherTab = { id: 8, url: "https://example.test/other", title: "Other" };
  let pageIdentity = { token: "document-a-fixture-token", origin: "https://example.test",
    href: tab.url, mutation_epoch: 0, mutation_tracking: true };
  let port;
  const grantedPermissions = new Set([...(nativePermission ? ["nativeMessaging"] : []), ...(downloadsPermission ? ["downloads"] : [])]);
  let randomCounter = 0;
  const permissions = {
    onAdded: { addListener: listener => { permissionListeners.push(listener); } },
    contains: async query => {
      permissionAPICalls += 1;
      if (query.permissions) return query.permissions.every(permission => grantedPermissions.has(permission));
      if (query.origins) {
        const pattern = query.origins[0];
        const count = (permissionChecks.get(pattern) || 0) + 1;
        permissionChecks.set(pattern, count);
        if (navigateAt === "permission-revoked-before-dispatch" && pattern === sitePattern && count >= 2) return false;
        return authorized && grantedOrigins.has(pattern);
      }
      return false;
    }
  };
  const downloads = {
    async download(options) {
      downloadCalls.push({ ...options });
      assert.deepEqual(Object.keys(options), ["url"], "download must not override browser defaults or provide local paths");
      const id = nextDownloadID++;
      downloadItems.set(id, { id, state: "in_progress", bytesReceived: 17, totalBytes: 80,
        filename: "/Users/example/secret-name.pdf", url: options.url });
      if (failDownloadStart) throw new Error("fixture lost download response");
      return id;
    },
    async search(query) {
      downloadSearches.push({ ...query });
      if (failDownloadSearch) throw new Error("fixture status lookup failed");
      return downloadItems.has(query.id) ? [{ ...downloadItems.get(query.id) }] : [];
    }
  };
  const storage = browserName === "firefox" ? { local: {
    async get(key) { return key in storedLocal ? { [key]: [...storedLocal[key]] } : {}; },
    async set(values) { for (const [key, value] of Object.entries(values)) storedLocal[key] = [...value]; }
  } } : { session: {
    async get(key) {
      if (failDownloadStorageRead) throw new Error("fixture session read failed");
      return { [key]: storedDownloadEntries.map(entry => ({ ...entry })) };
    },
    async set(values) {
      if (failDownloadStorageWrite) throw new Error("fixture session write failed");
      storedDownloadEntries = values.maccontrolDownloadRefsV1.map(entry => ({ ...entry }));
    }
  } };
  const runtime = {
    onMessage: { addListener: listener => { runtimeListener = listener; } },
    onStartup: { addListener() {} }, onInstalled: { addListener() {} },
    getURL: path => `moz-extension://fixture/${path}`,
    reload() { reloads += 1; },
    connectNative() {
      const onMessageListeners = [];
      port = {
        onMessage: { addListener: listener => onMessageListeners.push(listener) },
        onDisconnect: { addListener() {} },
        responses: [],
        postMessage(message) {
          if (message.type === "hello") {
            queueMicrotask(() => onMessageListeners.forEach(listener => listener({ type: "ready", browser: browserName })));
          } else {
            this.responses.push(message);
            this.resolveResponse?.(message);
          }
        }
      };
      nativeMessageListener = onMessageListeners;
      return port;
    }
  };
  if (!nativeAPI) delete runtime.connectNative;
  const tabs = {
    async query() { tabAPICalls += 1; return [{ ...tab }, { ...otherTab }]; },
    async get(tabID) { tabAPICalls += 1; return tabID === 7 ? { ...tab } : tabID === 8 ? { ...otherTab } : null; },
    async update(tabID, properties) {
      tabAPICalls += 1;
      navigationUpdates += 1;
      assert.equal(tabID, 7, "navigation must update the existing requested tab");
      assert.equal(typeof properties.url, "string");
      if (redirectURL) {
        tab.url = redirectURL;
      } else {
        tab.url = properties.url;
      }
      pageIdentity = { token: "document-after-navigation-fixture-token", origin: new URL(tab.url).origin,
        href: tab.url, mutation_epoch: 0, mutation_tracking: true };
      if (failNavigationUpdate) throw new Error("fixture lost update response");
      return { ...tab };
    },
    async create() { tabAPICalls += 1; createdTabs += 1; throw new Error("navigation must not create a tab"); },
    async sendMessage(tabID, message) {
      tabAPICalls += 1;
      if (message.command === "snapshot") {
        const identityBeforeRead = tabID === 7 ? { ...pageIdentity } : {
          token: "document-b-fixture-token", origin: "https://example.test", href: otherTab.url,
          mutation_epoch: 0, mutation_tracking: true
        };
        if (tabID === 7 && navigateAt === "snapshot") {
          tab.url = "https://outside.test/login";
          pageIdentity.href = tab.url;
          pageIdentity.origin = "https://outside.test";
          pageIdentity.token = "document-b-fixture-token";
        }
        if (tabID === 7 && navigateAt === "same-origin-navigation") {
          tab.url = "https://example.test/changed";
          pageIdentity.href = tab.url;
        }
        if (tabID === 7 && navigateAt === "authorization") authorized = false;
        if (tabID === 7 && navigateAt === "mutation") pageIdentity.mutation_epoch += 1;
        if (message.content_cursor && tabID === 8) return { content_cursor_error: true,
          document_identity: identityBeforeRead };
        return { items: [], truncated: false, ...(message.include_content ? {
          content: [{ type: "paragraph", text: "safe visible body" }], content_truncated: false,
          ...(!message.content_cursor ? { next_content_cursor: `bcp-${"a".repeat(48)}` } : {}),
          document_identity: identityBeforeRead
        } : {}) };
      }
      if (message.command === "identity") {
        return tabID === 7 ? { ...pageIdentity } : { token: "document-b-fixture-token",
          origin: "https://example.test", href: otherTab.url, mutation_epoch: 0, mutation_tracking: true };
      }
      if (message.command === "action" && pageAction) return pageAction();
      throw new Error("unexpected message");
    }
  };
  const scripting = {
    async executeScript() {
      tabAPICalls += 1;
      scriptRuns += 1;
      if (navigateAt === "injection-failed") throw new Error("fixture page refused the script");
      if (navigateAt === "injection") {
        tab.url = "https://outside.test/login";
        pageIdentity = { token: "document-b-fixture-token", origin: "https://outside.test", href: tab.url,
          mutation_epoch: 0, mutation_tracking: true };
      }
      return [];
    }
  };
  class FakeDate extends Date { static now() { return downloadNowValue; } }
  const context = { browser: { runtime, permissions, tabs, scripting, storage, ...(downloadsAPI ? { downloads } : {}) },
    MACCONTROL_BROWSER: browserName, URL, Promise, Map, Set, String, Number, Uint8Array,
    Boolean, Object, Array, Math, RegExp, Date: FakeDate, crypto: { getRandomValues(bytes) {
      randomCounter += 1;
      for (let index = 0; index < bytes.length; index += 1) bytes[index] = (randomCounter + index * 17) & 0xff;
      return bytes;
    } }, setTimeout, clearTimeout };
  vm.runInNewContext(backgroundSource, context, { filename: "background-core.js" });

  return {
    async connect() { await runtimeListener({ kind: "maccontrol-connect" }); },
    async request(message, requestID = "fixture-request") {
      return await new Promise((resolve, reject) => {
        const timeout = setTimeout(() => reject(new Error("native fixture request timed out")), 1000);
        port.resolveResponse = response => { clearTimeout(timeout); port.resolveResponse = null; resolve(response); };
        nativeMessageListener[0]({ request_id: requestID, ...message });
      });
    },
    get activityCounts() { return { tabAPICalls, permissionAPICalls }; },
    get scriptRuns() { return scriptRuns; },
    get navigationUpdates() { return navigationUpdates; },
    get createdTabs() { return createdTabs; },
    get downloadCalls() { return downloadCalls; },
    get downloadSearches() { return downloadSearches; },
    get storedDownloadEntries() { return storedDownloadEntries.map(entry => ({ ...entry })); },
    setDownloadState(state, properties = {}) {
      const item = [...downloadItems.values()].at(-1);
      assert.ok(item, "a download must have started before setting its state");
      Object.assign(item, properties, { state });
    },
    async send(message, url = "moz-extension://fixture/popup/popup.html") { return await runtimeListener(message, { url }); },
    async browserGrants(origins) {
      grantedPermissions.add("nativeMessaging");
      origins.forEach(origin => grantedOrigins.add(origin));
      await Promise.all(permissionListeners.map(listener => listener({ permissions: ["nativeMessaging"], origins })));
      for (let turn = 0; turn < 5; turn += 1) await new Promise(resolve => setImmediate(resolve));
    },
    get connected() { return Boolean(port); },
    get reloads() { return reloads; },
    get rememberedOrigins() { return [...(storedLocal.maccontrolGrantedOriginsV1 || [])]; },
    showDownloadAPI() { context.browser.downloads = downloads; },
    grantDownloadPermission() { grantedPermissions.add("downloads"); },
    revokeDownloadPermission() { grantedPermissions.delete("downloads"); },
    revokeOrigin(pattern) { grantedOrigins.delete(pattern); },
    advanceTime(milliseconds) { downloadNowValue += milliseconds; }
  };
}

// Firefox ignores a rule that contains a port, so the browser grants the host and the extension keeps the exact origin.
async function testFirefoxUsesOnlyTheChosenPort() {
  const host = "http://127.0.0.1/*";
  const site = "http://127.0.0.1:18431";
  const start = () => createBackgroundFixture({ browserName: "firefox", authorizedOrigins: [], rememberedOrigins: [],
    nativePermission: false, tabURL: `${site}/form` });
  const works = async (fixture, name) => {
    const tabs = await fixture.request({ command: "tabs" });
    assert.equal(tabs.tabs[0].authorized, true, name);
    const next = await fixture.request({ command: "navigate", tab_id: 7, url: `${site}/second` });
    assert.equal(next.delivered, true, name);
    assert.equal((await fixture.request({ command: "snapshot", tab_id: 7 })).ok, true, `${name}: after navigation`);
    for (const other of ["http://127.0.0.1:18432/", "http://127.0.0.1/", "https://127.0.0.1:18431/"]) {
      const refused = await fixture.request({ command: "navigate", tab_id: 7, url: other });
      assert.equal(refused.delivered, false, `${name}: ${other} was not chosen`);
    }
  };

  const open = start();
  await open.send({ kind: "maccontrol-grant-pending", origin: site });
  await open.browserGrants([host]);
  await open.send({ kind: "maccontrol-connect", origin: site });
  assert.deepEqual(open.rememberedOrigins, [site]);
  await works(open, "the popup stayed open");

  const closed = start();
  await closed.send({ kind: "maccontrol-grant-pending", origin: site });
  await closed.browserGrants([host]);
  assert.equal(closed.connected, true, "a grant must connect even if the prompt closed the popup");
  await works(closed, "the prompt closed the popup");

  const denied = start();
  await denied.send({ kind: "maccontrol-grant-pending", origin: site });
  await denied.send({ kind: "maccontrol-connect", origin: site });
  assert.deepEqual(denied.rememberedOrigins, [], "an origin is kept only once the browser granted its host");
  await denied.send({ kind: "maccontrol-grant-pending", origin: null });
  await denied.browserGrants([host]);
  assert.deepEqual(denied.rememberedOrigins, [], "a refused site must not be added by a later grant");

  const late = start();
  await late.send({ kind: "maccontrol-grant-pending", origin: site });
  late.advanceTime(5 * 60 * 1000);
  await late.browserGrants([host]);
  assert.deepEqual(late.rememberedOrigins, [], "a grant long after the click is not for that site");

  const page = start();
  await page.browserGrants([host]);
  await page.send({ kind: "maccontrol-grant-pending", origin: site }, `${site}/form`);
  await page.send({ kind: "maccontrol-connect", origin: site }, `${site}/form`);
  assert.deepEqual(page.rememberedOrigins, [], "only the popup may choose a site");
  assert.equal((await page.request({ command: "tabs" })).tabs[0].authorized, false);

  const chrome = createBackgroundFixture({ authorizedOrigins: [`${site}/*`], tabURL: `${site}/form` });
  await chrome.connect();
  assert.equal((await chrome.request({ command: "navigate", tab_id: 7, url: `${site}/second` })).delivered, true);
  assert.equal((await chrome.request({ command: "navigate", tab_id: 7, url: "http://127.0.0.1:18432/" })).delivered, false);

  const chromeClosed = createBackgroundFixture({ nativePermission: false });
  await chromeClosed.browserGrants(["https://example.test/*"]);
  assert.equal(chromeClosed.connected, true, "Chrome's prompt can close the popup too");
  assert.equal(chromeClosed.reloads, 0);
}

// Chrome 159 leaves connectNative out of a background script that was already running when it was granted.
async function testGrantRestartsABackgroundWithoutTheNativeAPI() {
  const running = createBackgroundFixture({ nativePermission: false, nativeAPI: false });
  await running.connect();
  assert.equal(running.reloads, 0, "nothing restarts before the permission is granted");
  await running.browserGrants(["https://example.test/*"]);
  assert.equal(running.reloads, 1, "the grant must restart the background script");
  const popup = createBackgroundFixture({ nativeAPI: false });
  assert.equal((await popup.send({ kind: "maccontrol-connect" })).state, "connecting");
  assert.equal(popup.reloads, 1, "opening the popup must repair a missed connection");
}

async function testOpeningThePopupReconnects() {
  const granted = loadPopup({ granted: true });
  await granted.settle();
  assert.deepEqual(granted.calls, [["send", { kind: "maccontrol-connect" }]]);
  const notGranted = loadPopup();
  await notGranted.settle();
  assert.deepEqual(notGranted.calls, []);
}

function loadPopup({ firefox = false, url = "https://example.test/page", downloads = undefined, granted = false,
  optional = ["nativeMessaging", "downloads"], answer = true } = {}) {
  const elements = {};
  for (const id of ["site", "status", "grant", "download-permission", "download-status"]) {
    elements[id] = { textContent: "", disabled: id === "grant" || id === "download-permission",
      addEventListener(_name, listener) { this.click = listener; } };
  }
  const calls = [];
  const browser = {
    runtime: {
      getManifest: () => ({ optional_permissions: optional, ...(firefox ? { browser_specific_settings: { gecko: {} } } : {}) }),
      sendMessage: async message => { calls.push(["send", { ...message }]); return { connected: true }; }
    },
    tabs: { query: async () => [{ url }] },
    permissions: {
      contains: async () => granted,
      request: async query => { calls.push(["request", JSON.parse(JSON.stringify(query))]); return answer; }
    },
    ...(downloads ? { downloads } : {})
  };
  vm.runInNewContext(popupSource, { browser, document: { getElementById: id => elements[id] }, URL, Error },
    { filename: "popup.js" });
  return { elements, calls, settle: () => new Promise(resolve => setImmediate(resolve)) };
}

async function testPopupOffersDownloadsBeforeTheirAPIExists() {
  for (const firefox of [false, true]) {
    const popup = loadPopup({ firefox });
    await popup.settle();
    const button = popup.elements["download-permission"];
    assert.equal(button.disabled, false, "the API is hidden until the permission is granted, so its absence must not block the button");
    assert.equal(button.textContent, "Enable browser download tracking");
    await button.click();
    assert.deepEqual(popup.calls, [["request", { permissions: ["downloads"] }]]);
    assert.equal(button.textContent, "Download tracking enabled");
  }
  const enabled = loadPopup({ granted: true });
  await enabled.settle();
  assert.equal(enabled.elements["download-permission"].disabled, true);
  const none = loadPopup({ optional: ["nativeMessaging"] });
  await none.settle();
  assert.equal(none.elements["download-permission"].disabled, true);
}

async function testPopupAsksForARuleTheBrowserCanMatch() {
  const url = "http://127.0.0.1:18431/form?q=1";
  const origin = "http://127.0.0.1:18431";
  const chrome = loadPopup({ url });
  await chrome.settle();
  await chrome.elements.grant.click();
  assert.deepEqual(chrome.calls, [
    ["request", { permissions: ["nativeMessaging"], origins: ["http://127.0.0.1:18431/*"] }],
    ["send", { kind: "maccontrol-connect", origin }]]);

  const firefox = loadPopup({ firefox: true, url });
  await firefox.settle();
  assert.match(firefox.elements.site.textContent, /asks for all of 127\.0\.0\.1; MacControl uses only port 18431/);
  const clicked = firefox.elements.grant.click();
  assert.equal(firefox.calls.at(-1)[0], "request", "Firefox accepts the request only directly after the click");
  await clicked;
  assert.deepEqual(firefox.calls, [
    ["send", { kind: "maccontrol-grant-pending", origin }],
    ["request", { permissions: ["nativeMessaging"], origins: ["http://127.0.0.1/*"] }],
    ["send", { kind: "maccontrol-connect", origin }]]);

  const refused = loadPopup({ firefox: true, url, answer: false });
  await refused.settle();
  await refused.elements.grant.click();
  assert.deepEqual(refused.calls.at(-1), ["send", { kind: "maccontrol-grant-pending", origin: null }]);
  assert.match(refused.elements.status.textContent, /was not granted/);
}

// Browsers give text fields, menus and file fields overflow: clip by default.
async function testFieldsKeepTheirNamesWithTheDefaultClip() {
  const clip = { overflow: "clip", overflowX: "clip", overflowY: "clip" };
  const input = new HTMLInputElement({ type: "text", value: "typed secret", style: clip, attributes: { "aria-label": "Note" } });
  const file = new HTMLInputElement({ type: "file", style: clip, attributes: { "aria-label": "Test file" } });
  const area = new HTMLTextAreaElement({ value: "area secret", style: { overflow: "auto" }, attributes: { placeholder: "Details" } });
  const menu = new HTMLSelectElement({ style: clip, attributes: { title: "Color" } });
  const cutOff = new HTMLInputElement({ type: "text", style: { ...clip, clipPath: "inset(50%)" }, attributes: { "aria-label": "cut off secret" } });
  const box = new Element("div", { style: { overflow: "hidden" }, rect: { left: 0, top: 0, width: 100, height: 40 } });
  const outside = new HTMLInputElement({ type: "text", style: clip, attributes: { "aria-label": "outside secret" },
    rect: { left: 90, top: 10, width: 60, height: 20 } });
  box.append(outside);
  file.files = [];
  const result = await makeDOMAgent([input, file, area, menu, cutOff, box]).getListener()({ command: "snapshot", max_items: 100 });
  const names = result.items.map(item => item.text);
  for (const name of ["Note", "Test file", "Details", "Color"]) assert.ok(names.includes(name), `${name} in ${JSON.stringify(names)}`);
  assert.doesNotMatch(JSON.stringify(result), /secret/);
}

async function testSnapshotsSayTheyWereRead() {
  const fixture = createBackgroundFixture();
  await fixture.connect();
  assert.equal((await fixture.request({ command: "snapshot", tab_id: 7 })).message, "Page snapshot read.");
  assert.equal((await fixture.request({ command: "snapshot", tab_id: 7, include_content: true })).message, "Page snapshot read.");
}

async function testDiagnosticsPingDoesNotReadTabsOrSiteData() {
  for (const browserName of ["chrome", "firefox"]) {
    const fixture = createBackgroundFixture({ browserName });
    await fixture.connect();
    const before = fixture.activityCounts;
    const requestID = browserName === "chrome"
      ? "00000000-0000-0000-0000-000000000001"
      : "00000000-0000-0000-0000-000000000002";
    const response = await fixture.request({ command: "diagnostics_ping" }, requestID);
    assert.deepEqual(JSON.parse(JSON.stringify(response)), {
      request_id: requestID, type: "diagnostics_pong", browser: browserName
    });
    assert.deepEqual(fixture.activityCounts, before, `${browserName} ping must not query tabs or permissions`);
    assert.equal(fixture.scriptRuns, 0, `${browserName} ping must not inject page scripts`);

    const invalid = await fixture.request({ command: "diagnostics_ping" }, "not-a-request-id");
    assert.equal(invalid.ok, false);
    assert.deepEqual(fixture.activityCounts, before, `${browserName} invalid ping must not query tabs or permissions`);
  }
}

async function testAuthorizationAndNavigation() {
  const denied = createBackgroundFixture({ authorized: false });
  await denied.connect();
  const deniedResult = await denied.request({ command: "snapshot", tab_id: 7, include_content: true });
  assert.equal(Object.hasOwn(deniedResult, "content"), false);
  assert.equal(deniedResult.user_action_required, true);
  assert.equal(denied.scriptRuns, 0);

  const allowed = createBackgroundFixture();
  await allowed.connect();
  const allowedResult = await allowed.request({ command: "snapshot", tab_id: 7, include_content: true });
  assert.deepEqual(JSON.parse(JSON.stringify(allowedResult.content)), [{ type: "paragraph", text: "safe visible body" }]);
  assert.match(allowedResult.next_content_cursor, /^bcp-[0-9a-f]{48}$/);
  assert.equal(Object.hasOwn(allowedResult, "document_identity"), false);
  assert.equal(allowed.scriptRuns, 1);

  const legacy = createBackgroundFixture();
  await legacy.connect();
  const legacyResult = await legacy.request({ command: "snapshot", tab_id: 7 });
  assert.equal(Object.hasOwn(legacyResult, "content"), false);

  for (const navigateAt of ["injection", "snapshot"]) {
    const racing = createBackgroundFixture({ navigateAt });
    await racing.connect();
    const racingResult = await racing.request({ command: "snapshot", tab_id: 7, include_content: true });
    assert.equal(Object.hasOwn(racingResult, "content"), false, `${navigateAt} navigation leaked content`);
    assert.equal(racingResult.user_action_required, true);
  }

  for (const navigateAt of ["same-origin-navigation", "authorization", "mutation"]) {
    const racing = createBackgroundFixture({ navigateAt });
    await racing.connect();
    const racingResult = await racing.request({ command: "snapshot", tab_id: 7, include_content: true });
    assert.equal(Object.hasOwn(racingResult, "content"), false, `${navigateAt} invalidated content`);
    assert.equal(racingResult.user_action_required, true);
  }

  const cursorSource = createBackgroundFixture();
  await cursorSource.connect();
  const cursorPage = await cursorSource.request({ command: "snapshot", tab_id: 7, include_content: true });
  const noOptIn = await cursorSource.request({ command: "snapshot", tab_id: 7,
    content_cursor: cursorPage.next_content_cursor });
  assert.equal(Object.hasOwn(noOptIn, "content"), false);
  assert.equal(noOptIn.user_action_required, true);
  const malformed = await cursorSource.request({ command: "snapshot", tab_id: 7, include_content: true,
    content_cursor: "forged" });
  assert.equal(Object.hasOwn(malformed, "content"), false);
  assert.equal(malformed.user_action_required, true);
  const crossTab = await cursorSource.request({ command: "snapshot", tab_id: 8, include_content: true,
    content_cursor: cursorPage.next_content_cursor });
  assert.equal(Object.hasOwn(crossTab, "content"), false);
  assert.equal(crossTab.user_action_required, true);
}

async function testAuthorizedExistingTabNavigation() {
  const allowed = createBackgroundFixture({ authorizedOrigins: [
    "https://example.test/*", "https://destination.test/*"
  ] });
  await allowed.connect();
  const result = await allowed.request({ command: "navigate", tab_id: 7,
    url: "https://destination.test/next?secret=value#section" });
  assert.equal(result.delivered, true);
  assert.equal(result.outcome_unknown, false);
  assert.equal(result.verified, false);
  assert.equal(result.tab_id, 7);
  assert.equal(result.url, "https://destination.test/next");
  assert.equal(Object.hasOwn(result, "content"), false);
  assert.equal(Object.hasOwn(result, "items"), false);
  assert.equal(allowed.navigationUpdates, 1);
  assert.equal(allowed.createdTabs, 0);
  assert.equal(allowed.scriptRuns, 0, "navigation must not inject or read page content");

  const destinationDenied = createBackgroundFixture({ authorizedOrigins: ["https://example.test/*"] });
  await destinationDenied.connect();
  const denied = await destinationDenied.request({ command: "navigate", tab_id: 7,
    url: "https://destination.test/next" });
  assert.equal(denied.delivered, false);
  assert.equal(denied.outcome_unknown, false);
  assert.equal(denied.user_action_required, true);
  assert.equal(destinationDenied.navigationUpdates, 0);
  assert.equal(destinationDenied.createdTabs, 0);

  const currentDenied = createBackgroundFixture({ authorized: false });
  await currentDenied.connect();
  const deniedCurrent = await currentDenied.request({ command: "navigate", tab_id: 7,
    url: "https://destination.test/next" });
  assert.equal(deniedCurrent.delivered, false);
  assert.equal(deniedCurrent.user_action_required, true);
  assert.equal(currentDenied.navigationUpdates, 0);

  const permissionRace = createBackgroundFixture({ authorizedOrigins: [
    "https://example.test/*", "https://destination.test/*"
  ], navigateAt: "permission-revoked-before-dispatch" });
  await permissionRace.connect();
  const raceResult = await permissionRace.request({ command: "navigate", tab_id: 7,
    url: "https://destination.test/next" });
  assert.equal(raceResult.delivered, false);
  assert.equal(raceResult.outcome_unknown, false);
  assert.equal(permissionRace.navigationUpdates, 0);

  for (const url of ["/relative", "javascript:alert(1)", "file:///tmp/test", "https://user:pass@destination.test/",
    "https://@destination.test/", `https://destination.test/${"x".repeat(4096)}`]) {
    const invalid = createBackgroundFixture({ authorizedOrigins: [
      "https://example.test/*", "https://destination.test/*"
    ] });
    await invalid.connect();
    const invalidResult = await invalid.request({ command: "navigate", tab_id: 7, url });
    assert.equal(invalidResult.delivered, false, url);
    assert.equal(invalidResult.outcome_unknown, false, url);
    assert.equal(invalid.navigationUpdates, 0, url);
    assert.equal(invalid.scriptRuns, 0, url);
  }

  const lost = createBackgroundFixture({ authorizedOrigins: [
    "https://example.test/*", "https://destination.test/*"
  ], failNavigationUpdate: true });
  await lost.connect();
  const lostResult = await lost.request({ command: "navigate", tab_id: 7,
    url: "https://destination.test/next" });
  assert.equal(lostResult.delivered, null);
  assert.equal(lostResult.outcome_unknown, true);
  assert.match(lostResult.message, /do not retry blindly/);
  assert.equal(lost.navigationUpdates, 1);
  assert.equal(lost.createdTabs, 0);

  const redirected = createBackgroundFixture({ authorizedOrigins: [
    "https://example.test/*", "https://destination.test/*"
  ], redirectURL: "https://unapproved.test/login" });
  await redirected.connect();
  const redirectedResult = await redirected.request({ command: "navigate", tab_id: 7,
    url: "https://destination.test/next" });
  assert.equal(redirectedResult.delivered, true);
  const redirectedSnapshot = await redirected.request({ command: "snapshot", tab_id: 7, include_content: true });
  assert.equal(Object.hasOwn(redirectedSnapshot, "content"), false);
  assert.equal(redirectedSnapshot.user_action_required, true);
  assert.equal(redirected.scriptRuns, 0, "an unapproved redirect must be rejected before DOM access");
}

async function testAuthorizedDownloadTracking() {
  const grants = ["https://example.test/*", "https://download.test/*"];
  const deniedPermission = createBackgroundFixture({ authorizedOrigins: grants });
  await deniedPermission.connect();
  const denied = await deniedPermission.request({ command: "download", tab_id: 7,
    url: "https://download.test/report.pdf?token=secret" });
  assert.equal(denied.status, "permission_required");
  assert.equal(deniedPermission.downloadCalls.length, 0, "a tool call must not request downloads permission");

  const deniedOrigin = createBackgroundFixture({ authorizedOrigins: ["https://example.test/*"], downloadsPermission: true });
  await deniedOrigin.connect();
  const originDenied = await deniedOrigin.request({ command: "download", tab_id: 7, url: "https://download.test/report.pdf" });
  assert.equal(originDenied.status, "permission_required");
  assert.equal(deniedOrigin.downloadCalls.length, 0);

  const deniedCurrent = createBackgroundFixture({ authorized: false, downloadsPermission: true });
  await deniedCurrent.connect();
  const currentDenied = await deniedCurrent.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  assert.equal(currentDenied.status, "permission_required");
  assert.equal(deniedCurrent.downloadCalls.length, 0);

  const allowed = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true });
  await allowed.connect();
  const started = await allowed.request({ command: "download", tab_id: 7,
    url: "https://download.test/report.pdf?token=secret#part" });
  assert.equal(started.status, "started");
  assert.equal(started.delivered, true);
  assert.equal(started.outcome_unknown, false);
  assert.match(started.download_ref, /^bcd-[0-9a-f]{48}$/);
  assert.equal(started.destination, "browser_default_downloads");
  assert.equal(allowed.downloadCalls.length, 1);
  assert.equal(allowed.scriptRuns, 0, "downloads must not inject scripts or read page DOM");
  assert.equal(allowed.downloadCalls[0].url, "https://download.test/report.pdf?token=secret#part");
  assert.deepEqual(JSON.parse(JSON.stringify(allowed.storedDownloadEntries.map(entry => ({ tab_id: entry.tab_id,
    source_origin: entry.source_origin, destination_origin: entry.destination_origin })))), [{ tab_id: 7,
    source_origin: "https://example.test", destination_origin: "https://download.test" }]);
  const visibleStart = JSON.stringify(started);
  for (const secret of ["report.pdf", "/Users/example/", "token=secret", "secret-name.pdf"]) {
    assert.equal(visibleStart.includes(secret), false, `download result leaked ${secret}`);
  }

  const inProgress = await allowed.request({ command: "download_status", tab_id: 7, download_ref: started.download_ref });
  assert.equal(inProgress.status, "in_progress");
  assert.equal(inProgress.bytes_received, 17);
  assert.equal(inProgress.file_size, null, "the eventual total is not reported as the current file size");
  assert.equal(inProgress.destination, "browser_default_downloads");
  assert.deepEqual(allowed.downloadSearches, [{ id: 100 }]);
  for (const secret of ["report.pdf", "/Users/example/", "download.test", "secret-name.pdf"]) {
    assert.equal(JSON.stringify(inProgress).includes(secret), false, `status result leaked ${secret}`);
  }
  allowed.setDownloadState("complete", { bytesReceived: 80, totalBytes: 80, fileSize: 80 });
  const complete = await allowed.request({ command: "download_status", tab_id: 7, download_ref: started.download_ref });
  assert.equal(complete.status, "complete");
  assert.equal(complete.bytes_received, 80);
  assert.equal(complete.file_size, 80);
  allowed.setDownloadState("interrupted", { error: "NETWORK_FAILED" });
  const interrupted = await allowed.request({ command: "download_status", tab_id: 7, download_ref: started.download_ref });
  assert.equal(interrupted.status, "interrupted");
  allowed.setDownloadState("interrupted", { error: "USER_CANCELED" });
  const cancelled = await allowed.request({ command: "download_status", tab_id: 7, download_ref: started.download_ref });
  assert.equal(cancelled.status, "cancelled");

  const wrongTab = await allowed.request({ command: "download_status", tab_id: 8, download_ref: started.download_ref });
  assert.equal(wrongTab.status, "unknown");
  assert.equal(allowed.downloadSearches.length, 4, "wrong-tab references must not query the downloads API");
  const malformed = await allowed.request({ command: "download_status", tab_id: 7, download_ref: "forged" });
  assert.equal(malformed.status, "unknown");
  assert.equal(allowed.downloadSearches.length, 4);
  assert.equal(allowed.createdTabs, 0, "downloads must not create a tab");

  const expired = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true });
  await expired.connect();
  const expiringStart = await expired.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  expired.advanceTime(30 * 60 * 1000);
  const expiredResult = await expired.request({ command: "download_status", tab_id: 7, download_ref: expiringStart.download_ref });
  assert.equal(expiredResult.status, "unknown");
  assert.equal(expired.downloadSearches.length, 0);

  const revoked = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true });
  await revoked.connect();
  const revokedStart = await revoked.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  revoked.revokeOrigin("https://download.test/*");
  const revokedStatus = await revoked.request({ command: "download_status", tab_id: 7, download_ref: revokedStart.download_ref });
  assert.equal(revokedStatus.status, "permission_required");
  assert.equal(revoked.downloadSearches.length, 0);
  revoked.grantDownloadPermission();
  revoked.revokeDownloadPermission();
  const noDownloadsPermission = await revoked.request({ command: "download_status", tab_id: 7, download_ref: revokedStart.download_ref });
  assert.equal(noDownloadsPermission.status, "permission_required");

  const revokedDownloads = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true });
  await revokedDownloads.connect();
  const permissionStart = await revokedDownloads.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  revokedDownloads.revokeDownloadPermission();
  const permissionStatus = await revokedDownloads.request({ command: "download_status", tab_id: 7,
    download_ref: permissionStart.download_ref });
  assert.equal(permissionStatus.status, "permission_required");
  assert.equal(revokedDownloads.downloadSearches.length, 0);

  const malformedURLs = ["/relative", "file:///tmp/file", "javascript:alert(1)",
    "https://user:pass@download.test/file", "https://@download.test/file"];
  for (const url of malformedURLs) {
    const invalid = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true });
    await invalid.connect();
    const result = await invalid.request({ command: "download", tab_id: 7, url });
    assert.equal(result.status, "invalid", url);
    assert.equal(invalid.downloadCalls.length, 0, url);
  }

  for (const browserName of ["chrome", "firefox"]) {
    // Browsers hide the downloads API until its permission is granted.
    const notYet = createBackgroundFixture({ browserName, authorizedOrigins: grants, downloadsAPI: false });
    await notYet.connect();
    const permissionFirst = await notYet.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
    assert.equal(permissionFirst.status, "permission_required", `${browserName} must ask for the permission, not report no support`);
    assert.equal(permissionFirst.user_action_required, true);
    notYet.grantDownloadPermission();
    const missing = await notYet.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
    assert.equal(missing.status, "unavailable");
    assert.equal(missing.delivered, false);
    assert.match(missing.message, /off and on/);
    assert.equal(notYet.downloadCalls.length, 0);
    notYet.showDownloadAPI();
    const started = await notYet.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
    assert.equal(started.status, "started", `${browserName} must notice an API that appears after the grant`);
  }

  const permissionRace = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true,
    navigateAt: "permission-revoked-before-dispatch" });
  await permissionRace.connect();
  const raced = await permissionRace.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  assert.equal(raced.status, "permission_required");
  assert.equal(permissionRace.downloadCalls.length, 0);

  const readFailure = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true, failDownloadStorageRead: true });
  await readFailure.connect();
  const unavailable = await readFailure.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  assert.equal(unavailable.status, "unavailable");
  assert.equal(readFailure.downloadCalls.length, 0);

  const lostStart = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true, failDownloadStart: true });
  await lostStart.connect();
  const unknownStart = await lostStart.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  assert.equal(unknownStart.delivered, null);
  assert.equal(unknownStart.outcome_unknown, true);
  assert.equal(unknownStart.download_ref, null, "an unknown download ID must not produce an unqueryable ref");
  assert.match(unknownStart.message, /download manager before deciding whether to retry/);
  assert.equal(lostStart.downloadCalls.length, 1);

  const lostStorage = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true, failDownloadStorageWrite: true });
  await lostStorage.connect();
  const storageUnknown = await lostStorage.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  assert.equal(storageUnknown.delivered, null);
  assert.equal(storageUnknown.outcome_unknown, true);
  assert.equal(storageUnknown.download_ref, null, "a ref is returned only when its lookup mapping was stored");
  assert.equal(lostStorage.downloadCalls.length, 1);

  const searchFailure = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true, failDownloadSearch: true });
  await searchFailure.connect();
  const searchStart = await searchFailure.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  const unavailableStatus = await searchFailure.request({ command: "download_status", tab_id: 7,
    download_ref: searchStart.download_ref });
  assert.equal(unavailableStatus.status, "unavailable");
  assert.equal(searchFailure.downloadCalls.length, 1);

  const firefox = createBackgroundFixture({ browserName: "firefox", authorizedOrigins: grants, downloadsPermission: true });
  await firefox.connect();
  const firefoxStart = await firefox.request({ command: "download", tab_id: 7, url: "https://download.test/a" });
  assert.equal(firefoxStart.status, "started");
  assert.equal(firefox.storedDownloadEntries.length, 0, "Firefox fixture exercises the session-only in-memory ref store");
  const firefoxStatus = await firefox.request({ command: "download_status", tab_id: 7, download_ref: firefoxStart.download_ref });
  assert.equal(firefoxStatus.status, "in_progress");

  const capped = createBackgroundFixture({ authorizedOrigins: grants, downloadsPermission: true });
  await capped.connect();
  for (let index = 0; index < 32; index += 1) {
    const result = await capped.request({ command: "download", tab_id: 7, url: `https://download.test/${index}` });
    assert.equal(result.status, "started");
  }
  const overCap = await capped.request({ command: "download", tab_id: 7, url: "https://download.test/overflow" });
  assert.equal(overCap.status, "limit_reached");
  assert.equal(capped.downloadCalls.length, 32);
}

async function testActionWithALostReplyHasAnUnknownOutcome() {
  const act = async options => {
    const fixture = createBackgroundFixture(options);
    await fixture.connect();
    return await fixture.request({ command: "action", tab_id: 7, ref: "mc-fixture01", action: "click" });
  };
  const closed = () => { throw new Error("A listener indicated an asynchronous response, but the message channel closed"); };
  for (const pageAction of [closed, () => undefined]) {
    const lost = await act({ pageAction });
    assert.equal(lost.delivered, null);
    assert.equal(lost.outcome_unknown, true);
    assert.equal(lost.verified, false);
    assert.match(lost.message, /fresh snapshot before deciding whether to retry/);
  }
  const noPage = await act({ pageAction: () => { throw new Error("Could not establish connection. Receiving end does not exist."); } });
  assert.equal(noPage.delivered, false, "a message that no page received did nothing");
  assert.notEqual(noPage.outcome_unknown, true);
  const refused = await act({ navigateAt: "injection-failed", pageAction: () => ({ delivered: true }) });
  assert.equal(refused.delivered, false, "nothing was sent before the page script ran");
  const answered = await act({ pageAction: () => ({ delivered: true, verified: false, message: "ok" }) });
  assert.equal(answered.delivered, true);
  assert.equal(answered.ok, true);
}

async function testHandshakeTimeoutReconnects() {
  const timers = [];
  const ports = [];
  let listener;
  const event = { addListener() {} };
  const runtime = {
    onMessage: { addListener: value => { listener = value; } }, onStartup: event, onInstalled: event,
    connectNative() {
      const received = [];
      // As in a browser, disconnect() does not fire onDisconnect on the side that calls it.
      const port = { disconnected: false, received, onMessage: { addListener: value => received.push(value) },
        onDisconnect: event, postMessage() {}, disconnect() { this.disconnected = true; } };
      ports.push(port);
      return port;
    }
  };
  vm.runInNewContext(backgroundSource, {
    browser: { runtime, permissions: { contains: async () => true } }, MACCONTROL_BROWSER: "chrome", URL,
    setTimeout(run, delay) { const timer = { run, delay, active: true }; timers.push(timer); return timer; },
    clearTimeout(timer) { if (timer) timer.active = false; }
  }, { filename: "background-core.js" });
  const fire = delay => {
    const timer = timers.find(entry => entry.active && entry.delay === delay);
    assert.ok(timer, `a ${delay} ms timer must be waiting`);
    timer.active = false;
    timer.run();
  };
  const settle = () => new Promise(resolve => setImmediate(resolve));

  const first = listener({ kind: "maccontrol-connect" });
  await settle();
  fire(5000);
  assert.equal((await first).connected, false);
  assert.equal(ports[0].disconnected, true);
  await settle();
  fire(2000);
  await settle();
  assert.equal(ports.length, 2, "a timed-out handshake must be tried again");
  ports[0].received.forEach(receive => receive({ type: "ready", browser: "chrome" }));
  ports[1].received.forEach(receive => receive({ type: "ready", browser: "chrome" }));
  await settle();
  assert.equal((await listener({ kind: "maccontrol-status" })).connected, true);
}

(async () => {
  await testDOMContentBoundaries();
  await testFileInputClickUsesVisualHandoffWithoutReadingOrDispatchingFileData();
  await testCheckboxActionsClickLikeAPerson();
  await testContentEditableEditingHosts();
  await testContentCursorPages();
  const unicodeJSON = await testUnicodeTruncation();
  await testSnapshotRefsRemainStableAcrossScanBudget();
  await testSnapshotStopsBeforeUnrefableControl();
  await testDiagnosticsPingDoesNotReadTabsOrSiteData();
  await testAuthorizationAndNavigation();
  await testAuthorizedExistingTabNavigation();
  await testAuthorizedDownloadTracking();
  await testActionWithALostReplyHasAnUnknownOutcome();
  await testHandshakeTimeoutReconnects();
  await testFirefoxUsesOnlyTheChosenPort();
  await testGrantRestartsABackgroundWithoutTheNativeAPI();
  await testOpeningThePopupReconnects();
  await testPopupOffersDownloadsBeforeTheirAPIExists();
  await testPopupAsksForARuleTheBrowserCanMatch();
  await testFieldsKeepTheirNamesWithTheDefaultClip();
  await testSnapshotsSayTheyWereRead();
  process.stdout.write(process.argv.includes("--emit-json") ? `${unicodeJSON}\n` : "browser content fixture passed\n");
})().catch(error => {
  process.stderr.write(`${error.stack || error}\n`);
  process.exitCode = 1;
});
