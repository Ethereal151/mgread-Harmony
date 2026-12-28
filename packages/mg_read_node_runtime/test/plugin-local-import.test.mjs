import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

import { createPluginArchive, PluginManager } from "../dist/index.js";

const fixture = fileURLToPath(new URL("./fixtures/standard-plugin/", import.meta.url));

test("local inbox import activates new sources and defers existing sources to restart", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "mgread-local-import-"));
  t.after(() => rm(root, { force: true, recursive: true }));
  const inbox = join(root, "inbox");
  await mkdir(inbox);
  const manager = new PluginManager(root, { pluginImportInboxRoot: inbox });
  await manager.initialize();
  t.after(() => manager.close());
  const first = join(inbox, "import-1.mgplugin");
  await createPluginArchive(fixture, first);
  assert.equal(await manager.importLocalInboxArtifact("import-1.mgplugin"), false);
  assert.equal((await manager.listInstalled())[0].status, "active");
  await assert.rejects(stat(first), { code: "ENOENT" });
  const second = join(inbox, "import-2.mgplugin");
  await createPluginArchive(fixture, second);
  assert.equal(await manager.importLocalInboxArtifact("import-2.mgplugin"), true);
  await assert.rejects(stat(second), { code: "ENOENT" });
  await assert.rejects(manager.importLocalInboxArtifact("../import-3.mgplugin"), { code: "invalid_request" });
});
