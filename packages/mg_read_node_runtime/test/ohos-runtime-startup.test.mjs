/** Test the OHOS VM startup boundary without loading a native Node library. */
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { compileFunction } from "node:vm";
import ts from "typescript";

test("OHOS promotes complete updates before initialization and isolates broken or conflicting batches", async () => {
  const source = await readFile(new URL(
    "../../mgread_plugin_runtime/ohos/src/main/ets/com/mgread/mgread_plugin_runtime/OhosRuntimePlugin.ets",
    import.meta.url,
  ), "utf8");
  const compiled = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, esModuleInterop: true },
    reportDiagnostics: true,
  });
  assert.deepEqual(compiled.diagnostics, []);
  const inbox = "/files/mgread-runtime/import-inbox";
  const id = char => char.repeat(32);
  const events = [];
  const api = {};
  const fs = {
    mkdirSync() {},
    listFileSync(path) {
      assert.equal(path, inbox);
      return [
        "update-incomplete", "update-" + id("a") + ".part", "update-" + id("b"),
        "update-" + id("c"), "batch-" + id("c"), "update-" + id("d"), "update-" + id("e"),
      ];
    },
    statSync(path) {
      events.push(["stat", path]);
      return {isDirectory: () => !path.endsWith(id("d"))};
    },
    renameSync(path, dest) {
      if (path.endsWith(id("b"))) throw new Error("write failed");
      events.push(["rename", path, dest]);
    },
  };
  const host = {
    runtimeVersion: () => "26.10.0",
    setProgressCallback() {},
    async initializeAsync(root, data, path) { events.push(["initialize", path]); },
  };
  compileFunction(compiled.outputText, ["exports", "require", "console"])(api, name => {
    if (name === "@ohos.file.fs") return {__esModule: true, default: fs};
    if (name === "libmgread_node_host.so") return {__esModule: true, default: host};
    if (name === "./OhosRuntimeProgressStreamHandler") return {__esModule: true, default: class {}};
    return {};
  }, {warn() { events.push(["warning"]); }});
  const plugin = new api.default();
  plugin.context = {filesDir: "/files"};
  plugin.assets = {getAssetFilePathBySubpath: path => path};
  plugin.prepareRuntimeAssets = async () => {};
  await plugin.startRuntime();
  await plugin.startRuntime();
  assert.deepEqual(events, [
    ["stat", inbox + "/update-" + id("b")], ["warning"],
    ["stat", inbox + "/update-" + id("d")],
    ["stat", inbox + "/update-" + id("e")],
    ["rename", inbox + "/update-" + id("e"), inbox + "/batch-" + id("e")],
    ["initialize", inbox],
  ]);
});
