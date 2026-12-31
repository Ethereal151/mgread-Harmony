/**
 * Run the actual ArkWeb queue and deadline logic with a fake platform view.
 * TypeScript loads the non-UI portion only. This cannot validate ArkUI or
 * replace the device tests for WebviewController and the native bridge.
 */
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { compileFunction } from "node:vm";
import ts from "typescript";

const source = await readFile(new URL(
  "../../mgread_plugin_runtime/ohos/src/main/ets/com/mgread/mgread_plugin_runtime/OhosArkWebHost.ets",
  import.meta.url,
), "utf8");
const compiled = ts.transpileModule(source.slice(0, source.indexOf("@Builder")), {
  compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, esModuleInterop: true },
  reportDiagnostics: true,
});
assert.deepEqual(compiled.diagnostics, []);
const api = {};
compileFunction(compiled.outputText, ["exports", "require"])(api, name => {
  if (name === "@ohos/flutter_ohos") return { PlatformView: class {}, PlatformViewFactory: class {} };
  if (name === "@ohos.web.webview") return { __esModule: true, default: { WebviewController: class {} } };
  if (name === "./OhosArkWebAccountStore") return {
    __esModule: true,
    default: class {},
    isAccountPluginId: id => id.startsWith("mgaccount_"),
    isValidAccountId: id => /^mgaccount_[0-9a-f]{32}$/.test(id),
  };
  throw new Error("Unexpected native dependency: " + name);
});

function fixture() {
  const host = new api.default();
  const events = [];
  host.getStreamHandler().onListen(null, {success: event => events.push(event)});
  const page = new api.OhosArkWebPlatformView("books", host);
  function send(operation, fields = {}) {
    return host.requestJson(JSON.stringify({
      pluginId: "books", pluginName: "Books", operation, timeoutMs: 200, ...fields,
    }));
  }
  return { host, page, send, events };
}

test("user dismissal hides the page without disposing its session", async () => {
  const { host, page, send, events } = fixture();
  page.markReady();
  await send("page.open", { visible: true });
  await new Promise((resolve, reject) => host.onMethodCall(
    { method: "dismiss", args: new Map([["pluginId", "books"]]) },
    { success: resolve, error: reject },
  ));
  assert.equal(page.visible, false);
  assert.equal(events.at(-1).get("visible"), false);
  await send("page.show");
  assert.equal(page.visible, true);
});

test("visible form actions report missing controls instead of succeeding", async () => {
  const { page, send } = fixture();
  page.markReady();
  await send("page.open", { visible: true });
  page.script = async () => "false";
  for (const action of ["native-input", "control-click"]) {
    await assert.rejects(send("interaction", {
      presentation: "visible", action, selector: "#missing", text: "value",
    }), { code: "interaction_required" });
  }
  page.script = async () => "true";
  const result = await send("interaction", {
    presentation: "visible", action: "native-input", selector: "#phone", text: "value",
  });
  assert.equal(result.accepted, true);
});

test("release, stale close and unsupported input never mount or change an ArkWeb page", async () => {
  const { page, send, events } = fixture();
  await send("page.release", {reservation: "old"});
  await send("page.close");
  await assert.rejects(send("page.open", {input: "headless"}), {code: "unsupported"});
  assert.deepEqual(events, []);
  page.markReady();
  await send("page.open", {visible: true});
  await send("page.release", {reservation: "old"});
  await assert.rejects(send("page.open", {background: true}), {code: "interaction_required"});
  assert.equal(page.visible, true);
});

test("cancel during Flutter mount stops the wait and never evaluates a late job", async () => {
  const { page, send } = fixture();
  const result = send("page.evaluate", {jobId: "mount"});
  await assert.rejects(send("cancel", {jobId: "mount"}), {code: "cancelled"});
  await assert.rejects(result, {code: "cancelled"});
  page.markReady();
  await assert.rejects(send("page.open", {deadlineUnixMs: Date.now() - 1}), {code: "timeout"});
});

test("a cancelled or expired queued navigation cannot stop or replace its predecessor", async () => {
  const { page, send } = fixture();
  page.markReady();
  const gate = Promise.withResolvers();
  const started = Promise.withResolvers();
  page.evaluate = async () => { started.resolve(); return gate.promise; };
  let loads = 0;
  let stops = 0;
  page.load = async () => { loads++; };
  page.stop = () => { stops++; };
  const running = send("page.evaluate", {jobId: "current", timeoutMs: 2000});
  await started.promise;
  const cancelled = send("page.navigate", {jobId: "cancelled"});
  const expired = send("page.navigate", {jobId: "expired", timeoutMs: 5});
  await assert.rejects(send("cancel", {jobId: "cancelled"}), {code: "cancelled"});
  await new Promise(resolve => setTimeout(resolve, 15));
  gate.resolve({value: 17});
  assert.deepEqual(await running, {value: 17});
  await assert.rejects(cancelled, {code: "cancelled"});
  await assert.rejects(expired, {code: "timeout"});
  assert.equal(stops, 0);
  assert.equal(loads, 0);
});

test("background work rechecks foreground ownership after waiting for the queue", async () => {
  const { page, send } = fixture();
  page.markReady();
  const gate = Promise.withResolvers();
  const held = page.runExclusive(() => gate.promise);
  const background = send("page.html", {background: true, jobId: "download"});
  await send("page.show");
  gate.resolve({});
  await held;
  await assert.rejects(background, {code: "interaction_required"});
});

test("cancelling an async script restores fetch and revokes late result writes", async () => {
  const { page, send } = fixture();
  const originalFetch = () => {};
  const window = {fetch: originalFetch};
  const started = Promise.withResolvers();
  const lateResult = Promise.withResolvers();
  let aborted = false;
  class FakeXHR {
    open() {}
    send() { started.resolve(); }
    abort() {
      aborted = true;
      this.onabort();
      this.onloadend();
    }
  }
  page.controller.getUrl = () => "https://example.org/";
  page.controller.runJavaScript = async source =>
    compileFunction("return " + source, ["window", "XMLHttpRequest", "lateResult"])(window, FakeXHR, lateResult.promise);
  page.markReady();
  const pending = send("page.evaluate", {
    jobId: "pending",
    timeoutMs: 1500,
    code: "try { await fetch('/books'); } catch {} return await lateResult;",
  });
  await started.promise;
  assert.notEqual(window.fetch, originalFetch);
  await assert.rejects(send("cancel", {jobId: "pending"}), {code: "cancelled"});
  await assert.rejects(pending, {code: "cancelled"});
  assert.equal(aborted, true);
  assert.equal(window.fetch, originalFetch);
  const nextFetch = () => {};
  window.fetch = nextFetch;
  lateResult.resolve(123);
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(window, {fetch: nextFetch});
  assert.deepEqual(await send("page.evaluate", {code: "return 42;", timeoutMs: 1000}), {value: 42});
  assert.deepEqual(window, {fetch: nextFetch});
});
