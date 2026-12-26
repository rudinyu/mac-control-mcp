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
import net from "node:net";
import path from "node:path";
import { randomUUID } from "node:crypto";
import vm from "node:vm";

const SOCKET_PATH_ENVIRONMENT_VARIABLE = "MACCONTROL_BROWSER_BRIDGE_SOCKET_PATH";
const FRAME_LIMIT = 1_000_000;
const IO_TIMEOUT_MS = 4_000;
const BROWSER = "chrome";
const NATIVE_HOST_NAME = "com.openai.maccontrol.browser.chrome";
const BACKGROUND_CORE_PATH = new URL("../BrowserExtension/shared/background-core.js", import.meta.url);

function plain(value) {
  return JSON.parse(JSON.stringify(value));
}

function withTimeout(promise, timeoutMs, label) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(`${label} exceeded its deadline`)), timeoutMs);
    }),
  ]).finally(() => clearTimeout(timer));
}

function encodeFrame(value) {
  const body = Buffer.from(JSON.stringify(value), "utf8");
  assert(body.length > 0 && body.length <= FRAME_LIMIT, "fixture frame is outside the wire bounds");
  const frame = Buffer.allocUnsafe(4 + body.length);
  frame.writeUInt32LE(body.length, 0);
  body.copy(frame, 4);
  return frame;
}

function writeFrame(stream, value, label) {
  const write = new Promise((resolve, reject) => {
    stream.write(encodeFrame(value), error => {
      if (error) reject(new Error(`${label} could not write its fixed fixture frame`));
      else resolve();
    });
  });
  return withTimeout(write, IO_TIMEOUT_MS, `${label} write`);
}

class FrameReader {
  constructor(stream, label) {
    this.buffer = Buffer.alloc(0);
    this.frames = [];
    this.waiters = [];
    this.failure = null;
    this.label = label;
    stream.on("data", chunk => {
      this.buffer = Buffer.concat([this.buffer, chunk]);
      this.pump();
    });
    stream.on("end", () => this.fail(new Error(`${this.label} closed before the fixture completed`)));
    stream.on("error", () => this.fail(new Error(`${this.label} failed during the fixture`)));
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
        this.fail(new Error(`${this.label} sent a frame outside the wire bounds`));
        return;
      }
      if (this.buffer.length < 4 + length) return;
      const body = this.buffer.subarray(4, 4 + length);
      this.buffer = this.buffer.subarray(4 + length);
      let value;
      try {
        value = JSON.parse(body.toString("utf8"));
      } catch {
        this.fail(new Error(`${this.label} sent invalid fixture JSON`));
        return;
      }
      if (!value || typeof value !== "object" || Array.isArray(value)) {
        this.fail(new Error(`${this.label} sent a non-object fixture frame`));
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
        reject(new Error(`${this.label} did not produce the expected fixture frame`));
      }, timeoutMs);
      this.waiters.push(waiter);
    });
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

function makeChromeAPI(child, page = null) {
  const permissionCalls = [];
  const unexpectedAPIAccesses = [];
  const nativeHostCalls = [];
  const postedMessages = [];
  const pendingWrites = [];
  const onMessage = eventHook();
  const onDisconnect = eventHook();
  const onRuntimeMessage = eventHook();
  const onStartup = eventHook();
  const onInstalled = eventHook();

  const port = {
    onMessage,
    onDisconnect,
    postMessage(message) {
      postedMessages.push(message);
      const pendingWrite = writeFrame(child.stdin, message, "synthetic Chrome Native Messaging port");
      pendingWrites.push(pendingWrite);
      void pendingWrite.catch(() => {});
    },
    disconnect() {},
  };

  const permissions = new Proxy({
    onAdded: { addListener() {} },
    contains(details, callback) {
      permissionCalls.push(details);
      if (page && details.origins) {
        queueMicrotask(() => callback(true));
        return;
      }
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

  const api = new Proxy({ runtime, permissions, ...page?.api }, {
    get(target, property, receiver) {
      if (Reflect.has(target, property)) return Reflect.get(target, property, receiver);
      unexpectedAPIAccesses.push(String(property));
      throw new Error("extension accessed tabs, page data, or another Chrome API");
    },
  });

  return {
    api,
    port,
    permissionCalls,
    unexpectedAPIAccesses,
    nativeHostCalls,
    postedMessages,
    pendingWrites,
    hooks: { onMessage, onDisconnect, onRuntimeMessage, onStartup, onInstalled },
  };
}

function loadProductionBackgroundCore(chromeFixture) {
  const source = readFileSync(BACKGROUND_CORE_PATH, "utf8");
  const context = vm.createContext({
    chrome: chromeFixture.api,
    MACCONTROL_BROWSER: BROWSER,
    URL,
    // The extension keeps trying to reconnect, which must not keep this fixture running.
    setTimeout: (...args) => setTimeout(...args).unref(),
    clearTimeout,
  });
  vm.runInContext(source, context, { filename: BACKGROUND_CORE_PATH.pathname });
  return vm.runInContext("MacControlBrowser", context);
}

function makePrivateSocketDirectory() {
  const directory = path.join("/private/tmp", `mcbe-${randomUUID().slice(0, 8)}`);
  assert(Buffer.byteLength(path.join(directory, "b"), "utf8") < 104,
    "synthetic Unix socket path exceeds the macOS sockaddr_un bound");
  mkdirSync(directory, { mode: 0o700 });
  try {
    chmodSync(directory, 0o700);
    const info = lstatSync(directory);
    assert(info.isDirectory() && info.uid === process.getuid(), "broker directory is not owned by this user");
    assert.equal(info.mode & 0o777, 0o700, "broker directory is not owner-only");
    return directory;
  } catch (error) {
    try {
      rmSync(directory, { recursive: true, force: true });
    } catch {
      // Preserve the verification failure while making a best-effort cleanup of this unique fixture path.
    }
    throw error;
  }
}

async function listenOnPrivateSocket(directory, socketPath) {
  const server = net.createServer();
  let resolveConnection;
  let rejectConnection;
  const connection = new Promise((resolve, reject) => {
    resolveConnection = resolve;
    rejectConnection = reject;
  });
  void connection.catch(() => {});
  server.once("connection", socket => {
    socket.setNoDelay(true);
    resolveConnection(socket);
  });
  server.once("error", () => rejectConnection(new Error("synthetic local broker failed to listen")));

  const listening = new Promise((resolve, reject) => {
    server.once("listening", resolve);
    server.once("error", () => reject(new Error("synthetic local broker failed to bind")));
  });
  server.listen(socketPath);
  try {
    await withTimeout(listening, IO_TIMEOUT_MS, "synthetic broker bind");
  } catch (error) {
    if (server.listening) await closeServer(server).catch(() => {});
    throw error;
  }
  try {
    chmodSync(socketPath, 0o600);
    const directoryInfo = lstatSync(directory);
    const socketInfo = lstatSync(socketPath);
    assert(directoryInfo.uid === process.getuid() && (directoryInfo.mode & 0o777) === 0o700,
      "broker directory changed from its private owner-only state");
    assert((socketInfo.mode & fsConstants.S_IFMT) === fsConstants.S_IFSOCK,
      "broker path is not a Unix socket");
    assert(socketInfo.uid === process.getuid() && (socketInfo.mode & 0o777) === 0o600,
      "broker socket is not private to the current user");
  } catch (error) {
    await closeServer(server).catch(() => {});
    throw error;
  }
  return { server, connection };
}

function closeServer(server) {
  if (!server || !server.listening) return Promise.resolve();
  return withTimeout(new Promise(resolve => server.close(resolve)), IO_TIMEOUT_MS,
    "synthetic broker shutdown");
}

function waitForExit(child, timeoutMs) {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve();
  return withTimeout(new Promise(resolve => child.once("exit", resolve)), timeoutMs, "native host child reap");
}

async function stopAndReap(child, socket) {
  if (socket && !socket.destroyed) socket.destroy();
  if (!child) return;
  if (child.exitCode !== null || child.signalCode !== null) return;
  if (child.stdin && !child.stdin.destroyed) child.stdin.end();
  try {
    await waitForExit(child, 1_000);
    return;
  } catch {
    child.kill("SIGTERM");
  }
  try {
    await waitForExit(child, 1_000);
    return;
  } catch {
    child.kill("SIGKILL");
  }
  await waitForExit(child, 1_000);
}

// A page that is busy, so the extension waits for its script to load before it can act.
function busyPage() {
  const page = { messages: [], finishLoading: null };
  page.loading = new Promise(resolve => { page.reportLoading = resolve; });
  page.api = {
    tabs: {
      get(id, callback) { queueMicrotask(() => callback({ id, url: "http://127.0.0.1/busy", title: "Busy" })); },
      sendMessage(id, message, callback) {
        page.messages.push(plain(message));
        queueMicrotask(() => callback({ delivered: true, verified: true, message: "done" }));
      },
    },
    scripting: {
      executeScript(details, callback) {
        page.finishLoading = () => callback([]);
        page.reportLoading();
      },
    },
  };
  return page;
}

async function runFixture(hostPath, refuse = false, busy = null) {
  const directory = makePrivateSocketDirectory();
  const socketPath = path.join(directory, "b");
  let server;
  let brokerSocket;
  let child;

  try {
    const broker = await listenOnPrivateSocket(directory, socketPath);
    server = broker.server;
    child = spawn(hostPath, [], {
      env: { [SOCKET_PATH_ENVIRONMENT_VARIABLE]: socketPath },
      stdio: ["pipe", "pipe", "pipe"],
    });
    child.stderr.on("data", () => {});
    const nativeReader = new FrameReader(child.stdout, "production native host");
    const page = busy ? busyPage() : null;
    const chromeFixture = makeChromeAPI(child, page);
    const extension = loadProductionBackgroundCore(chromeFixture);

    const connectionPromise = extension.ensureConnected();
    brokerSocket = await withTimeout(broker.connection, IO_TIMEOUT_MS, "native host broker connection");
    const brokerReader = new FrameReader(brokerSocket, "synthetic local broker");
    assert.deepEqual(await brokerReader.next(), { type: "hello", browser: BROWSER },
      "native host did not relay the exact Chrome hello identity to the broker");
    if (refuse) {
      await writeFrame(brokerSocket, { type: "refused", browser: BROWSER }, "synthetic local broker");
      const refusal = await nativeReader.next();
      assert.deepEqual(refusal, { type: "refused", browser: BROWSER }, "native host did not forward the refusal");
      chromeFixture.hooks.onMessage.emit(refusal);
      const refusedStatus = await withTimeout(connectionPromise, 6_000, "refused extension handshake");
      assert.equal(refusedStatus.connected, false, "a refused extension reported a connection");
      assert.match(refusedStatus.message, /Another profile/, "a refused extension did not say why");
      await waitForExit(child, 2_000);
      return;
    }
    await writeFrame(brokerSocket, { type: "ready", browser: BROWSER }, "synthetic local broker");

    const forwardedReady = await nativeReader.next();
    assert.deepEqual(forwardedReady, { type: "ready", browser: BROWSER },
      "native host emitted an unexpected Native Messaging handshake frame");
    chromeFixture.hooks.onMessage.emit(forwardedReady);
    const connectionStatus = await withTimeout(connectionPromise, 6_000,
      "production extension Native Messaging handshake");
    assert.deepEqual({ ...connectionStatus }, {
      state: "connected",
      connected: true,
      message: "MacControl is connected.",
    }, "production extension did not accept the exact Chrome ready identity");

    if (busy) {
      const request = { command: "action", request_id: randomUUID(), tab_id: 7, ref: "mc-fixture", action: "check" };
      await writeFrame(brokerSocket, request, "synthetic local broker");
      chromeFixture.hooks.onMessage.emit(await nativeReader.next());
      await withTimeout(page.loading, IO_TIMEOUT_MS, "busy page");
      if (busy === "dropped") {
        // MacControl drops the request while the page is busy. Chrome reports the host's exit as a disconnect.
        brokerSocket.destroy();
        await waitForExit(child, 2_000);
        chromeFixture.hooks.onDisconnect.emit(chromeFixture.port);
        page.finishLoading();
        await new Promise(resolve => setTimeout(resolve, 50));
        assert.deepEqual(page.messages, [], "the extension carried out an action that MacControl had dropped");
        return;
      }
      page.finishLoading();
      const reply = await brokerReader.next();
      assert.equal(reply.request_id, request.request_id, "the busy page's reply has another request ID");
      assert.equal(reply.delivered, true, "an action was not carried out once the page was ready");
      assert.equal(page.messages.length, 1, "an action did not reach the page exactly once");
      return;
    }

    const requestID = randomUUID();
    await writeFrame(brokerSocket, {
      command: "diagnostics_ping",
      request_id: requestID,
    }, "synthetic local broker");
    const forwardedPing = await nativeReader.next();
    assert.deepEqual(forwardedPing, {
      command: "diagnostics_ping",
      request_id: requestID,
    }, "host did not forward exactly the fixed diagnostic ping identity");
    chromeFixture.hooks.onMessage.emit(forwardedPing);

    const pong = await brokerReader.next();
    assert.deepEqual(pong, {
      request_id: requestID,
      type: "diagnostics_pong",
      browser: BROWSER,
    }, "production extension did not return the exact diagnostics pong identity");
    assert.deepEqual(chromeFixture.nativeHostCalls, [NATIVE_HOST_NAME],
      "extension connected to an unexpected native host or connected more than once");
    assert.deepEqual(plain(chromeFixture.permissionCalls), [{ permissions: ["nativeMessaging"] }],
      "extension accessed permission data outside the fixed synthetic nativeMessaging permission");
    assert.deepEqual(chromeFixture.unexpectedAPIAccesses, [],
      "extension accessed tabs, page data, or an unapproved browser API");
    assert.deepEqual(plain(chromeFixture.postedMessages), [
      { type: "hello", browser: BROWSER },
      { request_id: requestID, type: "diagnostics_pong", browser: BROWSER },
    ], "extension sent an unexpected Native Messaging payload");
    await Promise.all(chromeFixture.pendingWrites);
    assert.equal(chromeFixture.hooks.onMessage.count(), 1, "unexpected extension message listener count");
  } finally {
    try {
      await stopAndReap(child, brokerSocket);
    } finally {
      try {
        await closeServer(server);
      } finally {
        rmSync(directory, { recursive: true, force: true });
      }
    }
  }
}

async function main() {
  const hostPath = process.argv[2];
  if (!hostPath) throw new Error("usage: node browser_extension_native_host_e2e.mjs /path/to/mac-control-browser-host");
  const absoluteHostPath = path.resolve(hostPath);
  try {
    const info = lstatSync(absoluteHostPath);
    assert((info.mode & fsConstants.S_IFMT) === fsConstants.S_IFREG,
      "production native host path is not a regular file");
    accessSync(absoluteHostPath, fsConstants.X_OK);
  } catch {
    throw new Error("production mac-control-browser-host binary is missing or not executable");
  }
  await runFixture(absoluteHostPath);
  await runFixture(absoluteHostPath, true);
  await runFixture(absoluteHostPath, false, "answered");
  await runFixture(absoluteHostPath, false, "dropped");
  process.stdout.write("PASS: production Chrome extension core and native host completed a private synthetic diagnostics ping/pong; no browser, page, GUI, profile, MCP server, or Safari was used.\n");
}

main().catch(error => {
  const detail = error instanceof Error ? error.message : "unknown fixture failure";
  process.stderr.write(`FAIL: isolated production BrowserExtension/native-host diagnostics fixture: ${detail}\n`);
  process.exitCode = 1;
});
