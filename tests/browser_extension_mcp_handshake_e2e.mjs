import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import {
  accessSync,
  chmodSync,
  constants as fsConstants,
  lstatSync,
  mkdirSync,
  readFileSync,
  rmSync,
} from "node:fs";
import path from "node:path";
import { randomUUID } from "node:crypto";
import { StringDecoder } from "node:string_decoder";
import vm from "node:vm";

const SOCKET_PATH_ENVIRONMENT_VARIABLE = "MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH";
const FRAME_LIMIT = 1_000_000;
const IO_TIMEOUT_MS = 4_000;
const BROWSER = "chrome";
const NATIVE_HOST_NAME = "com.openai.maccontrol.browser.chrome";
const BACKGROUND_CORE_PATH = new URL("../BrowserExtension/shared/background-core.js", import.meta.url);

function withTimeout(promise, timeoutMs, label) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${label} exceeded its deadline`)), timeoutMs);
    }),
  ]).finally(() => clearTimeout(timer));
}

function plain(value) {
  return JSON.parse(JSON.stringify(value));
}

function encodeNativeFrame(value) {
  const body = Buffer.from(JSON.stringify(value), "utf8");
  assert(body.length > 0 && body.length <= FRAME_LIMIT, "fixture Native Messaging frame is outside the wire bounds");
  const frame = Buffer.allocUnsafe(4 + body.length);
  frame.writeUInt32LE(body.length, 0);
  body.copy(frame, 4);
  return frame;
}

function writeWithDeadline(stream, buffer, label) {
  const writing = new Promise((resolve, reject) => {
    stream.write(buffer, error => {
      if (error) reject(new Error(`${label} could not write its fixed fixture message`));
      else resolve();
    });
  });
  return withTimeout(writing, IO_TIMEOUT_MS, `${label} write`);
}

class NativeFrameReader {
  constructor(stream) {
    this.buffer = Buffer.alloc(0);
    this.frames = [];
    this.waiters = [];
    this.failure = null;
    stream.on("data", chunk => {
      this.buffer = Buffer.concat([this.buffer, chunk]);
      this.pump();
    });
    stream.on("end", () => this.fail(new Error("production native host closed its fixture output")));
    stream.on("error", () => this.fail(new Error("production native host fixture output failed")));
  }

  fail(error) {
    if (this.failure) return;
    this.failure = error;
    for (const waiter of this.waiters.splice(0)) {
      clearTimeout(waiter.timer);
      waiter.reject(error);
    }
  }

  pump() {
    while (this.buffer.length >= 4) {
      const length = this.buffer.readUInt32LE(0);
      if (length === 0 || length > FRAME_LIMIT) {
        this.fail(new Error("production native host emitted a frame outside the wire bounds"));
        return;
      }
      if (this.buffer.length < 4 + length) return;
      const body = this.buffer.subarray(4, 4 + length);
      this.buffer = this.buffer.subarray(4 + length);
      let value;
      try {
        value = JSON.parse(body.toString("utf8"));
      } catch {
        this.fail(new Error("production native host emitted invalid fixture JSON"));
        return;
      }
      if (!value || typeof value !== "object" || Array.isArray(value)) {
        this.fail(new Error("production native host emitted a non-object fixture frame"));
        return;
      }
      const waiter = this.waiters.shift();
      if (waiter) {
        clearTimeout(waiter.timer);
        waiter.resolve(value);
      } else {
        this.frames.push(value);
      }
    }
  }

  next(timeoutMs = IO_TIMEOUT_MS) {
    if (this.failure) return Promise.reject(this.failure);
    if (this.frames.length > 0) return Promise.resolve(this.frames.shift());
    return new Promise((resolve, reject) => {
      const waiter = { resolve, reject, timer: null };
      waiter.timer = setTimeout(() => {
        const index = this.waiters.indexOf(waiter);
        if (index >= 0) this.waiters.splice(index, 1);
        reject(new Error("production native host did not complete the expected handshake frame"));
      }, timeoutMs);
      this.waiters.push(waiter);
    });
  }
}

class MCPLineReader {
  constructor(stream) {
    this.buffer = "";
    this.decoder = new StringDecoder("utf8");
    this.lines = [];
    this.waiters = [];
    this.failure = null;
    stream.on("data", chunk => {
      this.buffer += this.decoder.write(chunk);
      this.pump();
    });
    stream.on("end", () => {
      this.buffer += this.decoder.end();
      this.pump();
      this.fail(new Error("production MCP server closed stdio before its response"));
    });
    stream.on("error", () => this.fail(new Error("production MCP server stdio failed")));
  }

  fail(error) {
    if (this.failure) return;
    this.failure = error;
    for (const waiter of this.waiters.splice(0)) {
      clearTimeout(waiter.timer);
      waiter.reject(error);
    }
  }

  pump() {
    while (true) {
      const newline = this.buffer.indexOf("\n");
      if (newline < 0) {
        if (Buffer.byteLength(this.buffer, "utf8") > FRAME_LIMIT) {
          this.fail(new Error("production MCP server emitted an oversized stdio line"));
        }
        return;
      }
      const line = this.buffer.slice(0, newline);
      this.buffer = this.buffer.slice(newline + 1);
      if (Buffer.byteLength(line, "utf8") === 0 || Buffer.byteLength(line, "utf8") > FRAME_LIMIT) {
        this.fail(new Error("production MCP server emitted an invalid stdio line length"));
        return;
      }
      let value;
      try {
        value = JSON.parse(line);
      } catch {
        this.fail(new Error("production MCP server emitted invalid stdio JSON"));
        return;
      }
      if (!value || typeof value !== "object" || Array.isArray(value)) {
        this.fail(new Error("production MCP server emitted a non-object stdio message"));
        return;
      }
      const waiter = this.waiters.shift();
      if (waiter) {
        clearTimeout(waiter.timer);
        waiter.resolve(value);
      } else {
        this.lines.push(value);
      }
    }
  }

  next(timeoutMs = IO_TIMEOUT_MS) {
    if (this.failure) return Promise.reject(this.failure);
    if (this.lines.length > 0) return Promise.resolve(this.lines.shift());
    return new Promise((resolve, reject) => {
      const waiter = { resolve, reject, timer: null };
      waiter.timer = setTimeout(() => {
        const index = this.waiters.indexOf(waiter);
        if (index >= 0) this.waiters.splice(index, 1);
        reject(new Error("production MCP server did not produce the expected stdio response"));
      }, timeoutMs);
      this.waiters.push(waiter);
    });
  }
}

class MCPClient {
  constructor(child) {
    this.child = child;
    this.reader = new MCPLineReader(child.stdout);
    this.nextID = 0;
    this.requests = [];
    this.notifications = [];
  }

  async request(method, params) {
    const id = ++this.nextID;
    this.requests.push(method);
    await writeWithDeadline(this.child.stdin,
      Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`, "utf8"),
      "synthetic MCP client");
    const response = await this.reader.next();
    assert.equal(response.jsonrpc, "2.0", "production MCP response did not use JSON-RPC 2.0");
    assert.equal(response.id, id, "production MCP response identity did not match the request");
    assert.equal(response.error, undefined, "production MCP request returned an error");
    assert(response.result && typeof response.result === "object",
      "production MCP request returned no result object");
    return response.result;
  }

  async notify(method, params) {
    this.notifications.push(method);
    const message = { jsonrpc: "2.0", method };
    if (params !== undefined) message.params = params;
    await writeWithDeadline(this.child.stdin,
      Buffer.from(`${JSON.stringify(message)}\n`, "utf8"), "synthetic MCP client");
  }
}

function eventHook() {
  const listeners = [];
  return {
    addListener(listener) {
      listeners.push(listener);
    },
    emit(value) {
      for (const listener of listeners) listener(value);
    },
    count() {
      return listeners.length;
    },
  };
}

function makeChromeAPI(hostChild) {
  const permissionCalls = [];
  const unexpectedAPIAccesses = [];
  const nativeHostCalls = [];
  const postedMessages = [];
  const pendingWrites = [];
  const onNativeMessage = eventHook();
  const onDisconnect = eventHook();
  const onRuntimeMessage = eventHook();
  const onStartup = eventHook();
  const onInstalled = eventHook();

  const port = {
    onMessage: onNativeMessage,
    onDisconnect,
    postMessage(message) {
      postedMessages.push(message);
      const write = writeWithDeadline(hostChild.stdin, encodeNativeFrame(message),
        "synthetic Chrome Native Messaging port");
      pendingWrites.push(write);
      void write.catch(() => {});
    },
    disconnect() {},
  };

  const permissions = new Proxy({
    onAdded: { addListener() {} },
    contains(details, callback) {
      permissionCalls.push(details);
      if (JSON.stringify(details) !== JSON.stringify({ permissions: ["nativeMessaging"] })) {
        throw new Error("extension requested permission data outside fixed nativeMessaging permission");
      }
      queueMicrotask(() => callback(true));
    },
  }, {
    get(target, property, receiver) {
      if (Reflect.has(target, property)) return Reflect.get(target, property, receiver);
      unexpectedAPIAccesses.push(`permissions.${String(property)}`);
      throw new Error("extension accessed an unapproved synthetic permission API");
    },
  });

  const runtime = {
    lastError: undefined,
    connectNative(name) {
      nativeHostCalls.push(name);
      if (name !== NATIVE_HOST_NAME) throw new Error("extension selected an unexpected native host");
      return port;
    },
    onMessage: onRuntimeMessage,
    onStartup,
    onInstalled,
  };

  const api = new Proxy({ runtime, permissions }, {
    get(target, property, receiver) {
      if (Reflect.has(target, property)) return Reflect.get(target, property, receiver);
      unexpectedAPIAccesses.push(String(property));
      throw new Error("extension accessed tabs, page data, or another Chrome API");
    },
  });

  return {
    api,
    permissionCalls,
    unexpectedAPIAccesses,
    nativeHostCalls,
    postedMessages,
    pendingWrites,
    hooks: { onNativeMessage, onDisconnect, onRuntimeMessage, onStartup, onInstalled },
  };
}

function loadProductionBackgroundCore(chromeFixture) {
  const source = readFileSync(BACKGROUND_CORE_PATH, "utf8");
  const context = vm.createContext({
    chrome: chromeFixture.api,
    MACCONTROL_BROWSER: BROWSER,
    setTimeout,
    clearTimeout,
  });
  vm.runInContext(source, context, { filename: BACKGROUND_CORE_PATH.pathname });
  return vm.runInContext("MacControlBrowser", context);
}

function makePrivateSocketDirectory() {
  const directory = path.join("/private/tmp", `mcmp-${randomUUID().slice(0, 12)}`);
  const socketPath = path.join(directory, "b");
  assert(Buffer.byteLength(socketPath, "utf8") < 104,
    "synthetic shared Unix socket path exceeds the macOS sockaddr_un bound");
  mkdirSync(directory, { mode: 0o700 });
  try {
    chmodSync(directory, 0o700);
    const info = lstatSync(directory);
    assert(info.isDirectory() && info.uid === process.getuid(),
      "synthetic shared socket directory is not owned by this user");
    assert.equal(info.mode & 0o777, 0o700, "synthetic shared socket directory is not owner-only");
    return { directory, socketPath };
  } catch (error) {
    try {
      rmSync(directory, { recursive: true, force: true });
    } catch {
      // Preserve the setup error while making a best-effort cleanup of this unique fixture path.
    }
    throw error;
  }
}

function assertPrivateSocket(socketPath) {
  const directoryInfo = lstatSync(path.dirname(socketPath));
  const info = lstatSync(socketPath);
  assert(directoryInfo.isDirectory() && directoryInfo.uid === process.getuid() &&
    (directoryInfo.mode & 0o777) === 0o700,
  "production bridge socket directory is not owner-only");
  assert((info.mode & fsConstants.S_IFMT) === fsConstants.S_IFSOCK,
    "production bridge path is not a Unix socket");
  assert(info.uid === process.getuid() && (info.mode & 0o777) === 0o600,
    "production bridge socket is not private to the current user");
}

function validateExecutable(executable, label) {
  const absolutePath = path.resolve(executable);
  try {
    const info = lstatSync(absolutePath);
    assert((info.mode & fsConstants.S_IFMT) === fsConstants.S_IFREG,
      `${label} path is not a regular file`);
    accessSync(absolutePath, fsConstants.X_OK);
  } catch {
    throw new Error(`${label} is missing or not executable`);
  }
  return absolutePath;
}

function spawnLocalProcess(executable, socketPath) {
  const child = spawn(executable, [], {
    env: { [SOCKET_PATH_ENVIRONMENT_VARIABLE]: socketPath },
    stdio: ["pipe", "pipe", "pipe"],
  });
  child.stderr.on("data", () => {});
  child.on("error", () => {});
  return child;
}

function waitForExit(child, timeoutMs, label) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return Promise.resolve();
  return new Promise((resolve, reject) => {
    const onExit = () => {
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(() => {
      child.removeListener("exit", onExit);
      reject(new Error(`${label} child did not exit before its cleanup deadline`));
    }, timeoutMs);
    child.once("exit", onExit);
  });
}

async function stopAndReap(child, label) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  if (child.stdin && !child.stdin.destroyed) child.stdin.end();
  try {
    await waitForExit(child, 1_000, label);
    return;
  } catch {
    child.kill("SIGTERM");
  }
  try {
    await waitForExit(child, 1_000, label);
    return;
  } catch {
    child.kill("SIGKILL");
  }
  await waitForExit(child, 1_000, label);
}

async function runFixture(serverPath, hostPath) {
  const { directory, socketPath } = makePrivateSocketDirectory();
  let serverChild;
  let hostChild;

  try {
    serverChild = spawnLocalProcess(serverPath, socketPath);
    const mcp = new MCPClient(serverChild);
    const initialized = await mcp.request("initialize", {
      protocolVersion: "2025-11-25",
      capabilities: {},
      clientInfo: { name: "synthetic-browser-handshake", version: "1" },
    });
    assert.equal(typeof initialized.protocolVersion, "string",
      "production MCP server did not negotiate a protocol version");
    await mcp.notify("notifications/initialized");
    const listed = await mcp.request("tools/list", {});
    assert(Array.isArray(listed.tools), "production MCP tools/list returned no tools array");
    const diagnosticsTool = listed.tools.find(tool => tool?.name === "mac_diagnostics");
    assert(diagnosticsTool, "production MCP tools/list did not expose mac_diagnostics");
    const inputSchema = diagnosticsTool.inputSchema;
    assert(inputSchema && inputSchema.type === "object", "mac_diagnostics input schema is not an object");
    assert.deepEqual(Object.keys(inputSchema.properties ?? {}), ["probe_browser_extensions"],
      "mac_diagnostics exposes unexpected input properties");
    assert.equal(inputSchema.properties.probe_browser_extensions.type, "boolean",
      "browser extension probe opt-in is not an exact boolean field");
    assert.equal(inputSchema.additionalProperties, false,
      "mac_diagnostics input schema accepts unlisted arguments");
    assert(!Array.isArray(inputSchema.required) || inputSchema.required.length === 0,
      "browser extension probe opt-in must remain optional");

    hostChild = spawnLocalProcess(hostPath, socketPath);
    const nativeReader = new NativeFrameReader(hostChild.stdout);
    const chromeFixture = makeChromeAPI(hostChild);
    const extension = loadProductionBackgroundCore(chromeFixture);
    const connectionPromise = extension.ensureConnected();

    const ready = await nativeReader.next();
    assert.deepEqual(ready, { type: "ready", browser: BROWSER },
      "production server/native host handshake did not return the exact Chrome ready identity");
    chromeFixture.hooks.onNativeMessage.emit(ready);
    const status = await withTimeout(connectionPromise, 6_000,
      "production extension Native Messaging handshake");
    assert.deepEqual({ ...status }, {
      state: "connected",
      connected: true,
      message: "MacControl is connected.",
    }, "production extension did not report the exact Chrome handshake as connected");
    assert.equal(hostChild.exitCode, null, "production native host exited after the ready handshake");
    assert.equal(serverChild.exitCode, null, "production MCP server exited after the ready handshake");

    const diagnostics = await mcp.request("tools/call", {
      name: "mac_diagnostics",
      arguments: {},
    });
    assert(Array.isArray(diagnostics.content) && diagnostics.structuredContent,
      "default mac_diagnostics did not return its structured report");
    for (const browser of ["chrome", "firefox"]) {
      assert.equal(diagnostics.structuredContent.browser_bridges?.[browser]?.error_code,
        "extension_connection_not_probed",
        `default mac_diagnostics probed ${browser} despite its absent opt-in`);
    }

    assertPrivateSocket(socketPath);
    assert.deepEqual(chromeFixture.nativeHostCalls, [NATIVE_HOST_NAME],
      "extension connected to an unexpected native host or connected more than once");
    assert.deepEqual(plain(chromeFixture.permissionCalls), [{ permissions: ["nativeMessaging"] }],
      "extension read permission data outside fixed synthetic nativeMessaging permission");
    assert.deepEqual(chromeFixture.unexpectedAPIAccesses, [],
      "extension accessed tabs, page data, or an unapproved browser API");
    assert.deepEqual(plain(chromeFixture.postedMessages), [{ type: "hello", browser: BROWSER }],
      "extension sent an unexpected Native Messaging payload or diagnostics request");
    assert.deepEqual(nativeReader.frames, [],
      "default mac_diagnostics sent a browser diagnostics ping over Native Messaging");
    await Promise.all(chromeFixture.pendingWrites);
    assert.equal(chromeFixture.hooks.onNativeMessage.count(), 1,
      "production extension installed an unexpected Native Messaging listener");
    assert.deepEqual(mcp.requests, ["initialize", "tools/list", "tools/call"],
      "fixture sent an MCP request outside initialize, tools/list, and default diagnostics");
    assert.deepEqual(mcp.notifications, ["notifications/initialized"],
      "fixture sent an unexpected MCP notification");
  } finally {
    try {
      await stopAndReap(hostChild, "production browser host");
    } finally {
      try {
        await stopAndReap(serverChild, "production MCP server");
      } finally {
        rmSync(directory, { recursive: true, force: true });
      }
    }
  }
}

async function main() {
  const [serverArgument, hostArgument] = process.argv.slice(2);
  if (!serverArgument || !hostArgument) {
    throw new Error("usage: node browser_extension_mcp_handshake_e2e.mjs /path/to/mac-control-mcp /path/to/mac-control-browser-host");
  }
  const serverPath = validateExecutable(serverArgument, "production mac-control-mcp binary");
  const hostPath = validateExecutable(hostArgument, "production mac-control-browser-host binary");
  await runFixture(serverPath, hostPath);
  process.stdout.write("PASS: production MCP initialize/tools/list/default mac_diagnostics and Chrome extension/native-host handshake completed on a private socket; default diagnostics sent no browser ping and the extension read no page data.\n");
}

main().catch(error => {
  const detail = error instanceof Error ? error.message : "unknown fixture failure";
  process.stderr.write(`FAIL: isolated production MCP/BrowserExtension handshake fixture: ${detail}\n`);
  process.exitCode = 1;
});
