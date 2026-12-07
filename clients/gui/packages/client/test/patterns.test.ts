// Every function that reads text from the plane, the daemon, a link or the person without a
// pattern that backtracks: each says the same words it said for the inputs it had, and on
// 100 000 of the character its old pattern tripped on it answers at once. The old patterns
// stay here as the reference the short inputs are held to; a long run of the wrong
// character made each of them take seconds.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  AuthSession,
  ErrorCodes,
  PlaneClient,
  TroupeRpcError,
  askPlane,
  cleanMessage,
  deviceWords,
  idpMetadata,
  initials,
  inlineParts,
  parseAgent,
  parseRule,
  planeAddress,
  releaseCore,
  ruleParts,
  sessionLinkText,
  stripTokens,
  toolOutcome,
  trimEnd,
  webAppLink,
  withFields,
} from "../src/index.js";
import type { Discovery, Entry } from "../src/index.js";

type ToolEntry = Extract<Entry, { kind: "tool" }>;

const N = 100_000;

/**
 * `f`'s answer, which it must give in under 500 ms. One walk over 100 000 characters takes a
 * few milliseconds, and up to about 50 with every core busy; a pattern that backtracks took
 * four seconds and more on each of these inputs, so the line between them stays clear
 * under the load a release run puts on the machine.
 */
async function quick<T>(what: string, f: () => T | Promise<T>): Promise<T> {
  const start = performance.now();
  const out = await f();
  const took = performance.now() - start;
  assert.ok(took < 500, `${what} took ${Math.round(took)} ms`);
  return out;
}

/** Strings from `alphabet`, every one up to `length`, by a fixed seed: the same each run. */
function strings(alphabet: string, count: number, length = 8): string[] {
  let state = 0x9e3779b9;
  const next = (): number => {
    state = (Math.imul(state ^ (state >>> 15), 0x2c1b3c6d) + 0x6d2b79f5) >>> 0;
    return state;
  };
  const out: string[] = [];
  for (let i = 0; i < count; i++) {
    let s = "";
    const n = next() % (length + 1);
    for (let j = 0; j < n; j++) s += alphabet[next() % alphabet.length];
    out.push(s);
  }
  return out;
}

describe("trimEnd", () => {
  it("takes the characters named off the end, and only there", () => {
    assert.equal(trimEnd("https://plane.test///", "/"), "https://plane.test");
    assert.equal(trimEnd("https://plane.test", "/"), "https://plane.test");
    assert.equal(trimEnd("///", "/"), "");
    assert.equal(trimEnd("", "/"), "");
    assert.equal(trimEnd("a*b**", "*"), "a*b");
    assert.equal(trimEnd("a \t \t", " \t"), "a");
    for (const s of strings("/a ", 500)) assert.equal(trimEnd(s, "/"), s.replace(/\/+$/, ""), JSON.stringify(s));
  });

  it("answers at once on a long run that does not reach the end", async () => {
    assert.equal(await quick("trimEnd", () => trimEnd(`${"/".repeat(N)}x`, "/").length), N + 1);
    assert.equal(await quick("trimEnd", () => trimEnd(`x${"/".repeat(N)}`, "/")), "x");
  });
});

describe("an address without its trailing slashes", () => {
  const long = `https://plane.test/${"/".repeat(N)}x`;

  it("is the same address it was", async () => {
    assert.equal(planeAddress("https://plane.test/troupe///"), "https://plane.test/troupe");
    assert.equal(webAppLink("https://app.test//", { kind: "session", id: "s 1" }), "https://app.test/#/session/s%201");
    assert.equal(
      sessionLinkText("s1", "https://plane.test", { console: "https://console.test///", privateSession: true }).split("\n")[1],
      "https://console.test/#/sessions/invited/s1",
    );
    assert.equal(new AuthSession({ planeUrl: "https://plane.test//" }).planeUrl, "https://plane.test");
    assert.equal(new PlaneClient("https://plane.test///").baseUrl, "https://plane.test");
  });

  it("answers at once on a long run of slashes", async () => {
    assert.equal(await quick("planeAddress", () => planeAddress(long)?.endsWith("/x")), true);
    assert.equal(await quick("webAppLink", () => webAppLink(long, { kind: "artifact", id: "a" }).endsWith("x/#/artifact/a")), true);
    const lines = await quick("sessionLinkText", () => sessionLinkText("s1", "https://plane.test", { console: long, privateSession: true }));
    assert.ok(lines.endsWith("x/#/sessions/invited/s1"));
    assert.equal(await quick("AuthSession", () => new AuthSession({ planeUrl: long }).planeUrl), long);
    assert.equal(await quick("PlaneClient", () => new PlaneClient(long).baseUrl), long);
  });

  it("asks the provider at its issuer without the trailing slashes", async () => {
    const asked: string[] = [];
    const fetchImpl = (async (url: string) => {
      asked.push(url);
      return new Response(JSON.stringify({ issuer: "i" }), { status: 200 });
    }) as unknown as typeof fetch;
    const discovery = (issuer: string): Discovery => ({ issuer, client_id: "c", token_endpoint: "t" }) as unknown as Discovery;
    await idpMetadata(discovery("https://idp.test/tenant//"), fetchImpl);
    assert.equal(asked[0], "https://idp.test/tenant/.well-known/openid-configuration");
    await quick("idpMetadata", () => idpMetadata(discovery(long), fetchImpl));
    assert.equal(asked[1], `${long}/.well-known/openid-configuration`);
  });

  it("names the plane in what the version policy says without them", async () => {
    const plane = (planeUrl: string, initialize: () => unknown) =>
      ({
        planeUrl,
        rpc: async (method: string) => (method === "initialize" ? initialize() : { desktop: { latest: "1.0.0" } }),
      }) as unknown as AuthSession;
    const served = () => ({});
    const refused = () => {
      throw new TroupeRpcError("initialize", { code: ErrorCodes.update_required, message: "update", data: {} });
    };
    const pinned = { algorithm: "ed25519", public_key: "k", fingerprint: "fp" };

    const unsigned = await askPlane(plane("https://plane.test//", served), "1.0.0");
    assert.equal(unsigned.state === "served" && unsigned.signature?.state === "unsigned" && unsigned.signature.line.split(" ")[0], "https://plane.test");
    const held = await askPlane(plane("https://plane.test//", refused), "1.0.0", pinned);
    assert.match(held.state === "served" && held.signature?.state === "refused" ? held.signature.sentence : "", /from https:\/\/plane\.test is not signed/);

    const longUnsigned = await quick("askPlane", () => askPlane(plane(long, served), "1.0.0"));
    assert.equal(longUnsigned.state === "served" && longUnsigned.signature?.state === "unsigned" && longUnsigned.signature.line.split(" ")[0], long);
    const longHeld = await quick("askPlane refused", () => askPlane(plane(long, refused), "1.0.0", pinned));
    assert.ok(longHeld.state === "served" && longHeld.signature?.state === "refused" && longHeld.signature.sentence.includes(`from ${long} is not signed`));
  });
});

describe("what a tool's output came to", () => {
  const outcome = (content: string, ok = true): string | null => toolOutcome({ kind: "tool", id: "t", name: "shell", content, ok } as unknown as ToolEntry);

  it("says what it said", () => {
    assert.equal(outcome("one line \n\n  \t"), "one line");
    assert.equal(outcome("boom\nat line 2\n  \n", false), "boom (2 lines)");
    assert.equal(outcome("a\nb\nc\n"), "3 lines");
  });

  it("answers at once on a long run of whitespace", async () => {
    assert.equal(await quick("toolOutcome", () => outcome(`${" ".repeat(N)}x`, false)), "x");
    assert.equal(await quick("toolOutcome", () => outcome(`x${" ".repeat(N)}`, false)), "x");
  });
});

describe("a new session's message with its spaces closed up", () => {
  const names = { profiles: ["p"], agents: ["a"] };
  const oldClean = (t: string) => t.replace(/[ \t]+/g, " ").replace(/ *\n */g, "\n").trim();
  const oldStrip = (t: string) => t.replace(/[ \t]{2,}/g, " ").replace(/[ \t]+$/gm, "").replace(/^[ \t]+/, "");

  it("closes them up as it did", () => {
    assert.equal(cleanMessage("  fix   the\t\tbug \n  then @p   ship \n", names), "fix the bug\nthen ship");
    assert.equal(stripTokens("  hello @p  there \t\nnext\t line  ", { profile: true }, names), "hello there\nnext line");
    assert.equal(stripTokens("a\tb  c", {}, names), "a\tb c");
    for (const s of strings(" \t\n\r x", 4000, 10)) {
      assert.equal(cleanMessage(s, names), oldClean(s), JSON.stringify(s));
      assert.equal(stripTokens(s, {}, names), oldStrip(s), JSON.stringify(s));
    }
  });

  // The old chains closed runs up before the patterns that end a line saw them, so these
  // were quick before too; they hold the walk that took their place to the same.
  it("answers at once on a long run of spaces or tabs", async () => {
    for (const blank of [" ", "\t"]) {
      assert.equal(await quick("cleanMessage", () => cleanMessage(`a${blank.repeat(N)}b`, names)), "a b");
      assert.equal(await quick("cleanMessage", () => cleanMessage(`a${blank.repeat(N)}\nb`, names)), "a\nb");
      assert.equal(await quick("stripTokens", () => stripTokens(`a${blank.repeat(N)}b`, {}, names)), "a b");
      assert.equal(await quick("stripTokens", () => stripTokens(`a${blank.repeat(N)}x\nb`, {}, names)), "a x\nb");
      assert.equal(await quick("stripTokens", () => stripTokens(`${blank.repeat(N)}b${blank.repeat(N)}`, {}, names)), "b");
    }
  });
});

describe("a person's initials", () => {
  const oldInitials = (name: string) => {
    const local = name.replace(/@.*$/, "").replace(/^.*[|:]/, "");
    const words = local.split(/[.\s_-]+/).filter(Boolean);
    const letters = words.length >= 2 ? (words[0]?.[0] ?? "") + (words[1]?.[0] ?? "") : (words[0] ?? local).slice(0, 2);
    return (letters || name.slice(0, 2)).toUpperCase();
  };

  it("are what they were", () => {
    assert.equal(initials("bob@example.com"), "BO");
    assert.equal(initials("idp|7f3a"), "7F");
    assert.equal(initials("Ada Lovelace"), "AL");
    assert.equal(initials("oidc:jane.doe@example.com"), "JD");
    for (const s of strings("@|:ab.\n\r  ", 20000, 10)) assert.equal(initials(s), oldInitials(s), JSON.stringify(s));
  });

  it("answer at once on a long run of @, | or :", async () => {
    assert.equal(await quick("initials @", () => initials(`${"@".repeat(N)}\nx`)), "@X");
    assert.equal(await quick("initials @", () => initials(`ab${"@".repeat(N)}`)), "AB");
    assert.equal(await quick("initials |", () => initials(`${"|".repeat(N)}ab`)), "AB");
    assert.equal(await quick("initials :", () => initials(`ab${":".repeat(N)}`)), "AB");
  });
});

/** What an agent file's value was written as before: a number's shape left plain, else quoted where YAML would read it as something else. */
const oldScalar = (value: string) => {
  const plain =
    value !== "" &&
    value === value.trim() &&
    !/^[-?:,[\]{}#&*!|>'"%@`]/.test(value) &&
    !/: |\s#|[\r\n\t]/.test(value) &&
    !value.endsWith(":") &&
    !/^(true|false|yes|no|on|off|null|~|[-+]?(\d[\d_]*)?\.?\d+([eE][-+]?\d+)?)$/i.test(value);
  return plain ? value : JSON.stringify(value);
};

describe("an agent's number fields", () => {
  const file = "---\nname: n\ndescription: d\n---\nbody\n";
  const written = (value: string) => withFields(file, { max_turns: value }).split("\n").find((l) => l.startsWith("max_turns:"));

  it("are written as they were for every short value", () => {
    for (const s of strings("1.+-ex_ ", 20000, 8)) {
      const value = s.trim();
      if (value === "") continue;
      assert.equal(written(s), `max_turns: ${/^[-+]?\d*\.?\d+$/.test(value) ? value : oldScalar(value)}`, JSON.stringify(s));
    }
  });

  it("are written as a number where they are one, quoted where not", () => {
    for (const n of ["12", "+3", "-4", ".5", "0.25", "-.5"]) assert.equal(written(n), `max_turns: ${n}`);
    assert.equal(written("1."), "max_turns: 1.");
    assert.equal(written("1e3"), 'max_turns: "1e3"');
    assert.equal(written("twelve"), "max_turns: twelve");
    assert.equal(written("1.2.3"), "max_turns: 1.2.3");
    assert.equal(parseAgent(withFields(file, { max_turns: " 7 " })).fields?.max_turns, "7");
  });

  it("answer at once on a long run of digits", async () => {
    assert.equal(await quick("withFields", () => written(`${"1".repeat(N)}x`)), `max_turns: ${"1".repeat(N)}x`);
    assert.equal(await quick("withFields .", () => written(`.${"1".repeat(N)}x`)), `max_turns: .${"1".repeat(N)}x`);
  });
});

describe("a string written so YAML reads it back", () => {
  const file = "---\nname: n\ndescription: d\n---\nbody\n";
  const written = (value: string) => withFields(file, { description: value }).split("\n").find((l) => l.startsWith("description:"));

  it("is quoted where it reads as a number, as it was", () => {
    for (const s of strings("1_.eE+-x", 20000, 9)) {
      if (s.trim() === "") continue;
      assert.equal(written(s), `description: ${oldScalar(s)}`, JSON.stringify(s));
    }
  });

  it("answers at once on a long run of digits", async () => {
    for (const long of [`${"1".repeat(N)}x`, `${"1_".repeat(N)}x`, `.${"1".repeat(N)}x`, `1${"1".repeat(N)}e`]) {
      assert.equal(await quick("scalar", () => written(long)), `description: ${long}`);
    }
  });
});

describe("a release's version without its pre-release part", () => {
  it("is what it was", () => {
    for (const v of ["0.53.0-beta", "v0.53.0", " 0.53.0+build.1 ", "0.53.0", "0.53.0-rc.1+x", "-x", "v"]) {
      assert.equal(releaseCore(v), v.trim().replace(/^v/, "").replace(/[-+].*$/, ""), v);
    }
  });

  it("answers at once on a long run of + or -", async () => {
    assert.equal(await quick("releaseCore +", () => releaseCore(`1${"+".repeat(N)}`)), "1");
    // A run on a line of its own: each `+` the old pattern tried ran on to the line break.
    for (const run of ["+", "-"]) {
      const version = `1${run.repeat(N)}\nx`;
      assert.equal(await quick(`releaseCore ${run}`, () => releaseCore(version)), version);
    }
  });
});

describe("an entry's inline Markdown", () => {
  const oldParts = (text: string) => {
    const parts: unknown[] = [];
    let last = 0;
    for (const m of text.matchAll(/`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\(([^)\s]+)\)|\*([^*\s][^*]*)\*/g)) {
      if (m.index > last) parts.push({ kind: "text", text: text.slice(last, m.index) });
      if (m[1] !== undefined) parts.push({ kind: "code", text: m[1] });
      else if (m[2] !== undefined) parts.push({ kind: "strong", text: m[2] });
      else if (m[5] !== undefined) parts.push({ kind: "em", text: m[5] });
      else if (/^https?:\/\//.test(m[4]!)) parts.push({ kind: "link", text: m[3]!, href: m[4]! });
      else parts.push({ kind: "text", text: m[3]! });
      last = m.index + m[0].length;
    }
    if (last < text.length) parts.push({ kind: "text", text: text.slice(last) });
    return parts;
  };

  it("is read into the pieces it was", () => {
    assert.deepEqual(inlineParts("see `x` and **b** then *e* at [docs](https://d.test/a) or [here](rel)"), oldParts("see `x` and **b** then *e* at [docs](https://d.test/a) or [here](rel)"));
    for (const s of strings("`*[]() a\nh", 20000, 12)) assert.deepEqual(inlineParts(s), oldParts(s), JSON.stringify(s));
    for (const s of strings("`*[]()x", 5000, 24)) assert.deepEqual(inlineParts(s), oldParts(s), JSON.stringify(s));
  });

  it("answers at once on a long run of *, [ or `", async () => {
    for (const run of ["*", "*a", "**", "[", "[a](", "[a]", "`", "` "]) {
      const parts = await quick(`inlineParts ${run}`, () => inlineParts(run.repeat(N)));
      assert.equal(parts.map((p) => p.text).join("").length > 0, true);
    }
  });
});

describe("a shell rule's ending", () => {
  it("is refused as it was", () => {
    const reason = (text: string) => {
      const read = parseRule(text);
      return read.ok ? null : read.reason;
    };
    assert.equal(reason("shell(git push:*:*)"), "shell(git push:*:*): drop the :*, since shell(git push) already matches every command that starts with it");
    assert.equal(reason("shell(git * push)"), "shell(git * push): a shell rule is a command prefix, which * may only end, as in git push*");
    assert.equal(parseRule("shell(git push***)").ok, true);
  });

  it("is read at once on a long run of * or :*", async () => {
    const read = await quick("parseRule *", () => parseRule(`shell(x${"*".repeat(N)}y)`));
    assert.equal(read.ok, false);
    const ok = await quick("parseRule *$", () => parseRule(`shell(x${"*".repeat(N)})`));
    assert.equal(ok.ok, true);
    const colons = await quick("parseRule :*", () => parseRule(`shell(x${":*".repeat(N)})`));
    assert.equal(colons.ok ? null : colons.reason.startsWith("shell(x:*"), true);
    assert.ok(!colons.ok && colons.reason.includes("since shell(x) already matches"));
  });
});

describe("a rule split into tool and pattern", () => {
  const oldParts = (text: string) => {
    const m = /^\s*([^(]*?)\s*(?:\((.*)\))?\s*$/s.exec(text);
    return m ? { tool: m[1] ?? "", pattern: m[2] ?? "" } : { tool: text, pattern: "" };
  };

  it("splits as it did", () => {
    assert.deepEqual(ruleParts("  shell ( git push ) \n"), { tool: "shell", pattern: " git push " });
    assert.deepEqual(ruleParts("shell(a"), { tool: "shell(a", pattern: "" });
    for (const s of strings("ab() \n\t", 20000, 10)) assert.deepEqual(ruleParts(s), oldParts(s), JSON.stringify(s));
  });

  it("answers at once on a long run of spaces or brackets", async () => {
    assert.deepEqual(await quick("ruleParts", () => ruleParts(`a${" ".repeat(N)}x(`)), { tool: `a${" ".repeat(N)}x(`, pattern: "" });
    assert.equal((await quick("ruleParts (", () => ruleParts(`a${"(".repeat(N)}`))).pattern, "");
    assert.equal((await quick("ruleParts )", () => ruleParts(`a(${")".repeat(N)}`))).pattern, ")".repeat(N - 1));
  });
});

describe("a push device's browser", () => {
  const device = (service: string) => deviceWords({ id: "d", name: null, service, added_at: "2026-12-07T00:00:00Z" });

  it("is named from its service's host", () => {
    assert.equal(device("fcm.googleapis.com"), "A Chrome or Edge browser");
    assert.equal(device("updates.push.services.mozilla.com"), "A Firefox browser");
    assert.equal(device("web.push.apple.com"), "A Safari browser");
    assert.equal(device("apple.com"), "A Safari browser");
  });

  it("is not named from a host that only ends in the service's name", () => {
    assert.equal(device("evilgoogleapis.com"), "A browser told through evilgoogleapis.com");
    assert.equal(device("notmozilla.com"), "A browser told through notmozilla.com");
    assert.equal(device("apple.com.example.test"), "A browser told through apple.com.example.test");
    assert.equal(device("example.test/fcm.googleapis.com"), "A browser told through example.test/fcm.googleapis.com");
    assert.equal(device("not a host"), "A browser told through not a host");
  });
});
