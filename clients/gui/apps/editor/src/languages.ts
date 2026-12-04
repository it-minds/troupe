// Which grammar a file is highlighted with, by its name. A file this does not know is shown
// as plain text, which is how today's reader showed every file.

import type { Extension } from "@codemirror/state";
import { StreamLanguage } from "@codemirror/language";
import { css } from "@codemirror/lang-css";
import { go } from "@codemirror/lang-go";
import { html } from "@codemirror/lang-html";
import { javascript } from "@codemirror/lang-javascript";
import { json } from "@codemirror/lang-json";
import { markdown } from "@codemirror/lang-markdown";
import { python } from "@codemirror/lang-python";
import { rust } from "@codemirror/lang-rust";
import { yaml } from "@codemirror/lang-yaml";
import { dockerFile } from "@codemirror/legacy-modes/mode/dockerfile";
import { erlang } from "@codemirror/legacy-modes/mode/erlang";
import { ruby } from "@codemirror/legacy-modes/mode/ruby";
import { shell } from "@codemirror/legacy-modes/mode/shell";
import { toml } from "@codemirror/legacy-modes/mode/toml";
import { elixir } from "codemirror-lang-elixir";

const BY_EXTENSION: Record<string, () => Extension> = {
  js: () => javascript(),
  mjs: () => javascript(),
  cjs: () => javascript(),
  jsx: () => javascript({ jsx: true }),
  ts: () => javascript({ typescript: true }),
  mts: () => javascript({ typescript: true }),
  cts: () => javascript({ typescript: true }),
  tsx: () => javascript({ typescript: true, jsx: true }),
  json: () => json(),
  md: () => markdown(),
  markdown: () => markdown(),
  py: () => python(),
  css: () => css(),
  html: () => html(),
  htm: () => html(),
  rs: () => rust(),
  yaml: () => yaml(),
  yml: () => yaml(),
  go: () => go(),
  ex: () => elixir(),
  exs: () => elixir(),
  erl: () => StreamLanguage.define(erlang),
  hrl: () => StreamLanguage.define(erlang),
  rb: () => StreamLanguage.define(ruby),
  sh: () => StreamLanguage.define(shell),
  bash: () => StreamLanguage.define(shell),
  zsh: () => StreamLanguage.define(shell),
  toml: () => StreamLanguage.define(toml),
};

const BY_NAME: Record<string, () => Extension> = {
  dockerfile: () => StreamLanguage.define(dockerFile),
  containerfile: () => StreamLanguage.define(dockerFile),
};

/** The grammar for `path`, or null for plain text. */
export function languageFor(path: string): Extension | null {
  const name = (path.split("/").pop() ?? "").toLowerCase();
  const byName = BY_NAME[name];
  if (byName) return byName();
  const dot = name.lastIndexOf(".");
  if (dot <= 0) return null;
  const make = BY_EXTENSION[name.slice(dot + 1)];
  return make ? make() : null;
}
