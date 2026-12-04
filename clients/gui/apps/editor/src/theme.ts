// The editor drawn in the app's own palette: every colour is one of the design tokens
// (`tokens.css`, generated from docs/design/themes), never a CodeMirror theme's. The grammar's
// token kinds take the roles the app's highlighted code gives them (the `.hl-*` rules in the
// desktop app's stylesheet): a keyword, a tag and a heading the accent; a name being defined
// the primary ink; a string, a number and a type the person palette's third, second and fifth
// hues; a comment and punctuation muted; what a diff adds or removes, its colours.

import { HighlightStyle, syntaxHighlighting } from "@codemirror/language";
import type { Extension } from "@codemirror/state";
import { EditorView } from "@codemirror/view";
import { tags as t } from "@lezer/highlight";

const chrome = EditorView.theme({
  "&": {
    height: "100%",
    color: "var(--text-body)",
    backgroundColor: "var(--bg-panel)",
    font: "var(--t-code)",
  },
  "&.cm-focused": { outline: "none" },
  ".cm-scroller": { font: "var(--t-code)", lineHeight: "1.6" },
  ".cm-content": { caretColor: "var(--text-primary)", padding: "var(--space-2) 0" },
  ".cm-cursor, .cm-dropCursor": { borderLeftColor: "var(--text-primary)" },
  "&.cm-focused > .cm-scroller > .cm-selectionLayer .cm-selectionBackground, .cm-selectionBackground, ::selection": {
    backgroundColor: "var(--bg-selected)",
  },
  ".cm-activeLine": { backgroundColor: "var(--bg-hover)" },
  ".cm-gutters": {
    backgroundColor: "var(--bg-sunken)",
    color: "var(--text-muted)",
    border: "none",
    borderRight: "var(--bw-hairline) solid var(--border-hairline)",
  },
  ".cm-activeLineGutter": { backgroundColor: "var(--bg-hover)", color: "var(--text-secondary)" },
  ".cm-searchMatch": { backgroundColor: "var(--waiting-bg)", outline: "var(--bw-hairline) solid var(--waiting-bd)" },
  ".cm-searchMatch.cm-searchMatch-selected": { backgroundColor: "var(--bg-selected)" },
  ".cm-selectionMatch": { backgroundColor: "var(--bg-hover)" },
  "&.cm-focused .cm-matchingBracket": { backgroundColor: "var(--bg-selected)", color: "var(--text-primary)" },
  ".cm-panels": { backgroundColor: "var(--bg-sunken)", color: "var(--text-body)", font: "var(--t-ui-small)" },
  ".cm-panels.cm-panels-top": { borderBottom: "var(--bw-hairline) solid var(--border-hairline)" },
  ".cm-panels.cm-panels-bottom": { borderTop: "var(--bw-hairline) solid var(--border-hairline)" },
  ".cm-panel input, .cm-panel button, .cm-textfield, .cm-button": {
    font: "var(--t-ui-small)",
    color: "var(--text-primary)",
    backgroundColor: "var(--bg-raised)",
    backgroundImage: "none",
    border: "var(--bw-hairline) solid var(--border-strong)",
    borderRadius: "var(--radius-xs)",
  },
  ".cm-panel input:focus-visible, .cm-panel button:focus-visible, .cm-textfield:focus-visible, .cm-button:focus-visible": {
    outline: "var(--bw-focus) solid var(--focus)",
    outlineOffset: "1px",
  },
  ".cm-tooltip": { backgroundColor: "var(--bg-raised)", color: "var(--text-body)", border: "var(--bw-hairline) solid var(--border-strong)" },
});

const syntax = HighlightStyle.define([
  { tag: [t.keyword, t.tagName, t.heading, t.controlKeyword, t.moduleKeyword, t.definitionKeyword, t.operatorKeyword], color: "var(--frame-accent)" },
  { tag: [t.definition(t.variableName), t.function(t.definition(t.variableName)), t.className, t.definition(t.propertyName)], color: "var(--text-primary)" },
  { tag: [t.string, t.special(t.string), t.regexp, t.character, t.link, t.url, t.escape], color: "var(--p3)" },
  { tag: [t.number, t.bool, t.null, t.atom], color: "var(--p2)" },
  { tag: [t.typeName, t.standard(t.variableName), t.standard(t.name), t.namespace, t.labelName], color: "var(--p5)" },
  { tag: [t.attributeName, t.propertyName, t.variableName, t.special(t.variableName)], color: "var(--text-secondary)" },
  { tag: [t.comment, t.quote, t.meta, t.punctuation, t.processingInstruction], color: "var(--text-muted)" },
  { tag: [t.comment, t.emphasis], fontStyle: "italic" },
  { tag: t.strong, fontWeight: "700" },
  { tag: t.inserted, color: "var(--diff-add-fg)" },
  { tag: t.deleted, color: "var(--diff-del-fg)" },
  { tag: t.invalid, color: "var(--error-fg)" },
]);

/** The editor's look, in the tokens of whichever palette and mode the page carries. */
export function appTheme(): Extension {
  return [chrome, syntaxHighlighting(syntax)];
}
