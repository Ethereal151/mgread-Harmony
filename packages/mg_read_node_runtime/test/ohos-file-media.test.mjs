/** Execute the ArkTS file owners with deterministic picker and AVPlayer doubles. */
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {compileFunction} from "node:vm";
import test from "node:test";
import ts from "typescript";

async function loadPlugin(packageName, fileName) {
  const path = `../../${packageName}/ohos/src/main/ets/com/mgread/${packageName}/${fileName}.ets`;
  const source = await readFile(new URL(path, import.meta.url), "utf8");
  const result = ts.transpileModule(source, {
    compilerOptions: {target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, esModuleInterop: true},
    reportDiagnostics: true,
  });
  assert.deepEqual(result.diagnostics, []);
  const load = compileFunction(result.outputText, ["exports", "require"]);
  return modules => {
    const api = {};
    load(api, name => ({__esModule: true, default: modules[name]}));
    return new api.default();
  };
}

const video = await loadPlugin("mgread_ohos_media", "OhosCachedVideoSource");
const stateWaiter = await loadPlugin("mgread_ohos_media", "OhosPlayerStateWaiter");
const system = await loadPlugin("mgread_ohos_system", "MgReadOhosSystemPlugin");
const mediaPath = "/files/video-downloads/" + "b".repeat(64) + "/video.mp4";
const url = "file://" + mediaPath;

test("player state waits use cached events and settle concurrent waits", async () => {
  const waiter = stateWaiter({});
  waiter.update("initialized");
  await waiter.waitFor("initialized");
  const first = waiter.waitFor("prepared");
  const second = waiter.waitFor("prepared");
  waiter.update("initialized");
  waiter.update("prepared");
  await Promise.all([first, second]);
  assert.equal(waiter.current(), "prepared");
  waiter.close();
});

test("player state waits reject on error, disposal, and timeout", async () => {
  const failed = stateWaiter({});
  const pending = failed.waitFor("initialized");
  failed.update("error");
  await assert.rejects(pending, /avplayer_state_error/);
  await assert.rejects(failed.waitFor("prepared"), /avplayer_state_error/);
  const closed = stateWaiter({});
  const waiting = closed.waitFor("prepared");
  closed.close();
  await assert.rejects(waiting, /avplayer_state_released/);
  await assert.rejects(closed.waitFor("initialized"), /avplayer_state_released/);
  const timed = stateWaiter({});
  await assert.rejects(timed.waitFor("initialized", 5), /avplayer_state_timeout_initialized/);
  timed.update("initialized");
  await timed.waitFor("initialized");
  timed.close();
});

test("cancelling playback leaves other state waits intact", async () => {
  const waiter = stateWaiter({});
  const playing = waiter.waitFor("playing");
  const prepared = waiter.waitFor("prepared");
  waiter.cancel("playing");
  await assert.rejects(playing, /avplayer_wait_cancelled/);
  waiter.update("prepared");
  await prepared;
  waiter.close();
});

function fixture() {
  const opened = [];
  const closed = [];
  const copied = [];
  const replies = [];
  const fs = {
    OpenMode: {READ_ONLY: 1, READ_WRITE: 2, CREATE: 4, TRUNC: 8},
    async open(path, mode) { opened.push([path, mode]); return {fd: opened.length}; },
    async close(file) { closed.push(file.fd); },
    async stat() { return {size: 7}; },
    async copyFile(src, dst) { copied.push([src, dst]); },
    async unlink(path) { copied.push(["unlink", path]); },
  };
  const picker = {
    DocumentSaveOptions: class {},
    DocumentSelectOptions: class {},
    DocumentViewPicker: class {
      async select(options) {
        assert.equal(options.maxSelectNumber, 1);
        assert.deepEqual(options.fileSuffixFilters, [".txt,.epub"]);
        return ["file://docs/测试.EPUB"];
      }
      async save(options) {
        assert.deepEqual(options.fileSuffixChoices, [".mp4"]);
        return ["file://docs/视频.mp4"];
      }
    },
  };
  const modules = {
    "@ohos.file.fs": fs, "@ohos.file.picker": picker,
    "@ohos.file.fileuri": {FileUri: class {constructor(uri) { this.name = uri.split("/").at(-1); }}},
    "./OhosNetworkEventStreamHandler": class {},
  };
  const source = video(modules);
  const plugin = system(modules);
  plugin.context = {cacheDir: "/cache"};
  const invoke = (method, args) => new Promise((resolve, reject) => {
    plugin.onMethodCall({method, args: new Map(Object.entries(args))}, {
      success(value) { replies.push("success"); resolve(value); },
      error(code, message) { replies.push(code); reject(new Error(code + ": " + message)); },
    });
  });
  return {source, fs, opened, closed, copied, invoke, picker, replies};
}

test("cached video holds the app-owned media descriptor until release, closing only once", async () => {
  const f = fixture();
  const player = {};
  await f.source.attach(player, "/files", url);
  assert.deepEqual(f.opened, [[mediaPath, 1]]);
  assert.deepEqual(player.fdSrc, {fd: 1, offset: 0, length: 7});
  assert.deepEqual(f.closed, []);
  await f.source.close();
  await f.source.close();
  await assert.rejects(f.source.attach(player, "/files", url), /unavailable/);
  assert.deepEqual(f.closed, [1]);
});

test("video release during fs.open closes the late result without binding the old player", async () => {
  const f = fixture();
  const player = {};
  const opening = f.source.attach(player, "/files", url);
  await f.source.close();
  await assert.rejects(opening, /cancelled/);
  assert.deepEqual(f.closed, [1]);
  assert.deepEqual(player, {});
});

test("only published cache paths reach fs.open", async () => {
  const f = fixture();
  for (const path of ["file:///files/secret", "https://example.org/movie.mp4",
    url.replace("video.mp4", "../video.mp4"), url + "?query", url.replace("video.mp4", "entry.json")]) {
    await assert.rejects(f.source.attach({}, "/files", path), /video_cache/);
  }
  assert.deepEqual(f.opened, []);
});

test("document selection preserves the name separately and closes both descriptors", async () => {
  const f = fixture();
  const result = await f.invoke("pickLocalFile", {image: false, maxBytes: 8});
  assert.equal(result.get("name"), "测试.EPUB");
  assert.match(result.get("path"), /^\/cache\/mgread-local-\d+-\d+$/);
  assert.deepEqual(f.copied, [[1, 2]]);
  assert.deepEqual(f.closed, [2, 1]);
});

test("cancellation and oversized documents leave no open files", async () => {
  const f = fixture();
  await assert.rejects(f.invoke("pickLocalFile", {image: false, maxBytes: 6}), /local_file_too_large/);
  assert.deepEqual(f.closed, [1]);
  assert.equal(f.opened.length, 1);
  f.picker.DocumentViewPicker.prototype.select = async () => [];
  assert.equal(await f.invoke("pickLocalFile", {image: false, maxBytes: 8}), null);
  assert.equal(f.opened.length, 1);
});

test("video export keeps the extension and closes both sides on a failed copy", async () => {
  const f = fixture();
  f.fs.copyFile = async () => { throw new Error("no space"); };
  await assert.rejects(f.invoke("exportFile", {path: mediaPath, suggestedName: "视频.mp4"}), /no space/);
  assert.deepEqual(f.closed, [2, 1]);
});

test("an interrupted document copy cleans up and reports a single picker error", async () => {
  const f = fixture();
  f.fs.copyFile = async () => { throw new Error("read interrupted"); };
  await assert.rejects(f.invoke("pickLocalFile", {image: false, maxBytes: 8}), /pick_failed: read interrupted/);
  assert.deepEqual(f.closed, [2, 1]);
  assert.deepEqual(f.copied, [["unlink", f.opened[1][0]]]);
  assert.deepEqual(f.replies, ["pick_failed"]);
});
