---
number: 1151
title: A web app artifact is built where commands run and published as its files, from a template Troupe ships as a skill; nothing bundles in the browser
date: 2026-12-03
status: accepted
issue: 1352
paths:
  - apps/troupe_core/priv/skills/web-app-artifact/SKILL.md
  - apps/troupe_core/lib/troupe/skills.ex
  - apps/troupe_core/lib/troupe/agent/hold.ex
  - scripts/artifact-template-check.mjs
gist: Multi-file web artifacts are built in the session (esbuild, iife, fonts as data:, relative paths) and published as files; Troupe ships the template as skill web-app-artifact, lowest layer, offered where publish_artifact is; the host is not relaxed
---

- **Built where commands run, published as files.** A React app is built in the session's
  workspace, on a laptop or a pod, and `publish_artifact` publishes what the build wrote.
  The browser gets no bundler and fetches no package by name. Not chosen: Sandpack,
  esbuild-wasm, Babel standalone or import maps in the page; each needs `'unsafe-eval'`,
  `'wasm-unsafe-eval'`, a Service Worker or a package host, which the artifacts host forbids,
  and the host's policy is not relaxed for them.
- **The template's settings are what the host lets through.** A bundler's default output
  is blocked: Vite writes a module script and `crossorigin` loads, which the sandbox's null
  origin refuses even for the page's own files, absolute `/assets/` paths, which miss the
  artifact's address, and its preload helper's `fetch`; esbuild has no loader for a font by
  default, and a font written as a file is a CORS read too. So the template is esbuild
  alone: one `iife` script loaded with `<script src defer>`, relative paths, CSS bundled into
  a file, fonts as `data:` addresses, images as files, no source maps. The publish warning
  is the check: the plane's test publishes the committed build and asserts it is empty.
- **A fixed set.** `react`, `react-dom` and `esbuild`, pinned. The skill says anything else
  will not load. They come from the npm registry or the mirror npm is set to; on a pod the
  registry must be in the profile's egress, and the release's worker image has no `node`,
  so there the skill is listed as unable to run until an image of the profile's own has it.
- **Troupe ships skills, in `priv/skills/`, as the lowest layer.** Shipped with the harness
  so it reaches a laptop and a pod alike, where a default bundle would reach only pods.
  Each is offered to every agent where it can be done (`web-app-artifact` where
  `publish_artifact` is), so a session that cannot publish is not told how. A bundle's
  skill of its name replaces it, and on a laptop so does the person's or the repository's;
  on a pod it beats the working copy's, as Troupe's built-in agents do, and the loser is
  listed as skipped.

Left open: a dev server or any process behind an artifact; previews of a running app;
`node` in the release's worker image.

Undone, an agent either bundles in the page and the host blocks it, or publishes a default
build that loads nothing, or relaxes the host for a bundler that then runs any code it is
handed.
