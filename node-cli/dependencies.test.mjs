import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const read = file => JSON.parse(readFileSync(new URL(file, import.meta.url)));
const project = read("package.json");
const lock = read("package-lock.json");
const allowed = {
  "@clack/core": "1.0.1", "@clack/prompts": "1.0.1",
  picocolors: "1.1.1", sisteransi: "1.0.5",
};

test("only the private renderer and four pinned registry archives", () => {
  assert.ok(Number(process.versions.node.split(".")[0]) >= 22);
  assert.equal(project.private, true);
  assert.equal(project.type, "module");
  assert.equal(project.bin, undefined);
  assert.equal(project.engines.node, ">=22");
  assert.deepEqual(project.dependencies, { "@clack/prompts": "1.0.1" });
  assert.deepEqual(project.scripts, { test: "node --test *.test.mjs" });
  assert.equal(lock.lockfileVersion, 3);
  assert.deepEqual(lock.packages[""].dependencies, project.dependencies);
  assert.deepEqual(Object.keys(lock.packages).sort(), ["", ...Object.keys(allowed).map(n => "node_modules/" + n)]);
});

for (const [name, version] of Object.entries(allowed)) {
  test(name + " has an exact lock, license and no install hooks", () => {
    const key = "node_modules/" + name;
    const record = lock.packages[key];
    const pkg = read(key + "/package.json");
    assert.equal(record.version, version);
    assert.equal(pkg.name, name);
    assert.equal(pkg.version, version);
    assert.equal(record.resolved, `https://registry.npmjs.org/${name}/-/${name.split("/").at(-1)}-${version}.tgz`);
    assert.match(record.integrity, /^sha512-[A-Za-z0-9+/]{86}==$/);
    assert.equal(record.license, name === "picocolors" ? "ISC" : "MIT");
    assert.equal(pkg.license, record.license);
    assert.equal(record.hasInstallScript, undefined);
    for (const hook of ["preinstall", "install", "postinstall"]) {
      assert.equal(pkg.scripts?.[hook], undefined);
    }
  });
}
