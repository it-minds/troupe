// The GUI's test suites under full load: each pass runs the console's, the desktop app's
// and the editor's vitest suites at once, each with as many workers as the machine has
// cores and its files and tests in a shuffled order, the protocol client's suite beside
// them, and stops at the first pass that fails.
//
//   pnpm test:load                  three passes, each with a seed of its own
//   pnpm test:load 1                one pass (the light check's and the nightly's)
//   pnpm test:load 1 --seed 4711    the order a failed pass printed, again
//
// `pnpm test` runs each suite with vitest's own share of the cores and in the files' order,
// which is the order every run before it passed in. A test that waits on a proxy (a thing
// true before and after what it means to wait for) passes there and fails one run in ten
// on a busy machine, which is what a release's six runs of the suites are. Here four
// suites ask for every core at once, so each is slower than alone, and the order changes
// each pass, so a test that leans on another's leftovers fails too. Each pass prints its
// seed first, and a failed pass prints the command that runs that order again.

import { spawn } from "node:child_process";
import { availableParallelism } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const APPS = ["console", "desktop", "editor"];
// The protocol client's suite runs beside them as `pnpm test` runs it, on Node's runner, which
// has no shuffle: it is here for the load it adds and so that a pass is every suite.
const CLIENT = ["--test", "--import", "tsx", "--import", "./test/support/image-reads.ts", "test/**/*.test.ts"];

function usage(why: string): never {
  console.error(`test:load: ${why}\nusage: pnpm test:load [passes] [--seed <n>]`);
  process.exit(2);
}

let passes = 3;
let seed: number | null = null;
const args = process.argv.slice(2);
for (let i = 0; i < args.length; i++) {
  const arg = args[i]!;
  if (arg === "--seed") {
    seed = Number(args[++i]);
    if (!Number.isSafeInteger(seed) || seed < 0) usage(`the seed is a whole number, not ${args[i] ?? "nothing"}`);
  } else if (/^\d+$/.test(arg) && Number(arg) > 0) {
    passes = Number(arg);
  } else {
    usage(`${arg} is neither a number of passes nor --seed`);
  }
}

const workers = availableParallelism();

/** An app's vitest suite in the pass's order, with every core. */
function app(name: string, passSeed: number): Promise<boolean> {
  const dir = join(root, "apps", name);
  const vitest = join(dir, "node_modules", "vitest", "vitest.mjs");
  return suite(name, dir, [vitest, "run", "--sequence.shuffle", `--sequence.seed=${passSeed}`, `--maxWorkers=${workers}`]);
}

/** One suite, its lines said with its name in front; resolves to whether it passed. */
function suite(name: string, dir: string, argv: string[]): Promise<boolean> {
  return new Promise((done) => {
    const child = spawn(process.execPath, argv, { cwd: dir, stdio: ["ignore", "pipe", "pipe"] });
    for (const [from, to] of [
      [child.stdout, process.stdout],
      [child.stderr, process.stderr],
    ] as const) {
      let rest = "";
      from.setEncoding("utf8");
      from.on("data", (chunk: string) => {
        const lines = (rest + chunk).split("\n");
        rest = lines.pop() ?? "";
        for (const line of lines) to.write(`${name}: ${line}\n`);
      });
      from.on("end", () => {
        if (rest !== "") to.write(`${name}: ${rest}\n`);
      });
    }
    child.on("error", (e) => {
      console.error(`${name}: the suite did not start: ${e.message}`);
      done(false);
    });
    child.on("close", (code) => done(code === 0));
  });
}

for (let pass = 1; pass <= passes; pass++) {
  const passSeed = seed ?? Math.floor(Math.random() * 2 ** 31);
  console.log(`test:load: pass ${pass} of ${passes}, seed ${passSeed}, ${workers} workers for each of ${APPS.join(", ")}; the client beside them`);
  const names = [...APPS, "client"];
  const passed = await Promise.all([...APPS.map((name) => app(name, passSeed)), suite("client", join(root, "packages", "client"), CLIENT)]);
  const failed = names.filter((_, i) => !passed[i]);
  if (failed.length > 0) {
    console.error(`test:load: pass ${pass} of ${passes} FAILED in ${failed.join(", ")}, seed ${passSeed}`);
    console.error(`test:load: the same order again: pnpm test:load 1 --seed ${passSeed}`);
    process.exit(1);
  }
  console.log(`test:load: pass ${pass} of ${passes} passed, seed ${passSeed}`);
}
