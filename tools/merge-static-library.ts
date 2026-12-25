/** Append object files to an existing static library without parsing Mach-O. */
import { run } from "./lib/home";

const args = process.argv.slice(2);
if (args.length < 3) throw new Error("usage: merge-static-library.ts OUTPUT BASE OBJECT...");
const output = args[0], base = args[1], objects = args.slice(2);
const slash = output.lastIndexOf("/");
if (slash > 0) {
  const made = run(["mkdir", "-p", output.slice(0, slash)]);
  if (made.exitCode !== 0) throw new Error(made.stderr || "cannot create archive output directory");
}
const copied_tmp = `${output}.tmp.${process.pid}`;
const cleanup = (): void => {
  run(["rm", "-f", copied_tmp]);
};
try {
  const copied = run(["cp", base, copied_tmp]);
  if (copied.exitCode !== 0) throw new Error(copied.stderr || "cannot copy base archive");
  const archived = run(["xcrun", "ar", "-q", copied_tmp].concat(objects));
  if (archived.exitCode !== 0) throw new Error(archived.stderr || "cannot append archive members");
  const indexed = run(["xcrun", "ranlib", copied_tmp]);
  if (indexed.exitCode !== 0) throw new Error(indexed.stderr || "cannot index merged archive");
  const moved = run(["mv", "-f", copied_tmp, output]);
  if (moved.exitCode !== 0) throw new Error(moved.stderr || "cannot atomically move merged archive");
} catch (err) {
  cleanup();
  throw err;
}
