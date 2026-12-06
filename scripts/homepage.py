#!/usr/bin/env python3
"""Build the site's home page from `homepage/` into a directory.

    python scripts/homepage.py --out DIR

Writes into DIR and nowhere else; the repository is only read. In order:

  1. Copies `homepage/` into DIR: the page, its stylesheets, its script, its images and the
     fonts kept there. The Markdown notes and the replay's data stay behind.
  2. Copies Figtree 400, 700 and 900 and their licence from `docs/assets/fonts/`, where the
     documentation already keeps them, into DIR/fonts, so no font is committed twice.
     Copies the favicons from the plane's `priv/static/brand/`, which
     `scripts/brand-icons.py` draws from the mask, for the same reason.
  3. Checks that `homepage/themes.css`, which `pnpm tokens` generates in clients/gui, is there,
     and that every width in a media query in `homepage/home.css`, the one length that
     stylesheet writes out because a media query cannot read a custom property, is the
     value of one of its `--bp-*` breakpoint tokens.
  4. Fills the page's placeholders:
       <!--inject:quick-start:sh-->, <!--inject:quick-start:powershell-->
           the first block docs/quick-start.md marks for that shell, under its heading
           "1. Install", verbatim (HTML-escaped). A missing marker is an error, so the page
           cannot show an install command the quick start, which CI runs, does not.
       <!--inject:replay-->, <!--inject:pause-->
           the hero's replay, drawn from homepage/replay/refused-curl.json, paused where it
           stops: a call a rule refused, or else an approval.
     A placeholder left unfilled is an error.

Python's standard library only.
"""

import argparse
import difflib
import html
import json
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "homepage"
QUICK_START = ROOT / "docs" / "quick-start.md"
FONTS = ROOT / "docs" / "assets" / "fonts"
# The mark as a favicon, drawn by scripts/brand-icons.py into the plane's static files.
BRAND = ROOT / "apps" / "troupe_plane" / "priv" / "static" / "brand"
ICONS = ["favicon.svg", "favicon.ico", "apple-touch-icon.png"]
DOC_FONTS = ["figtree-latin-400-normal.woff2", "figtree-latin-700-normal.woff2", "figtree-latin-900-normal.woff2", "figtree-OFL.txt"]
REPLAY = SOURCE / "replay" / "refused-curl.json"
NOT_PUBLISHED = {".md"}


def fail(message):
    sys.exit(f"homepage: {message}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--out", required=True, help="the directory to write the home page into")
    out = Path(ap.parse_args().out).resolve()

    # Only the output is written. Refuse a directory that is the repository, holds it, or
    # is one of the trees this reads.
    if out == ROOT or out in ROOT.parents or out == Path(out.anchor):
        fail(f"refusing to write into {out}")
    for tree in (SOURCE, ROOT / "docs", ROOT / "scripts", ROOT / "clients"):
        if out == tree or tree in out.parents:
            fail(f"refusing to write into {out}, inside {tree.relative_to(ROOT)}")

    page = (SOURCE / "index.html").read_text(encoding="utf-8")
    page = inject_quick_start(page)
    page = inject_replay(page)
    left = re.findall(r"<!--inject:[^>]*-->", page)
    if left:
        fail(f"homepage/index.html has placeholders nothing fills: {', '.join(sorted(set(left)))}")

    themes = SOURCE / "themes.css"
    if not themes.is_file() or "Generated from" not in themes.read_text(encoding="utf-8")[:200]:
        fail("homepage/themes.css is missing or not generated: run `pnpm tokens` in clients/gui")
    check_breakpoints(themes.read_text(encoding="utf-8"), (SOURCE / "home.css").read_text(encoding="utf-8"))

    out.mkdir(parents=True, exist_ok=True)
    for src in sorted(SOURCE.rglob("*")):
        rel = src.relative_to(SOURCE)
        if src.is_dir() or src.suffix in NOT_PUBLISHED or rel.parts[0] == "replay" or rel.name == "index.html":
            continue
        copy(src, out / rel)
    for name in DOC_FONTS:
        copy(FONTS / name, out / "fonts" / name)
    for name in ICONS:
        copy(BRAND / name, out / name)
    (out / "index.html").write_text(page, encoding="utf-8", newline="\n")
    print(f"homepage: wrote {out / 'index.html'}")


def copy(src, dst):
    if not src.is_file():
        fail(f"{src.relative_to(ROOT)} is missing")
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)


# -- the install commands ---------------------------------------------------------------

def check_breakpoints(themes, css):
    """Every `(min-width: …)` or `(max-width: …)` in home.css is a `--bp-*` token's value."""
    tokens = dict(re.findall(r"--bp-([\w-]+):\s*([^;]+);", themes))
    if not tokens:
        fail("homepage/themes.css carries no --bp-* breakpoint tokens")
    by_value = {value.strip(): name for name, value in tokens.items()}
    for line_no, line in enumerate(css.splitlines(), 1):
        for width in re.findall(r"\((?:min|max)-width:\s*([^)]+)\)", line):
            if width.strip() not in by_value:
                known = ", ".join(f"--bp-{n} {v}" for n, v in tokens.items())
                fail(f"homepage/home.css:{line_no}: the breakpoint {width.strip()} is no breakpoint token ({known})")


def quick_start_block(shell):
    """The first block docs/quick-start.md marks `<!-- quick-start: <shell> -->`, under "1. Install".

    The marker must be the line just above the opening fence, as `scripts/quick-start-blocks`
    (which CI runs) reads it.
    """
    lines = QUICK_START.read_text(encoding="utf-8").replace("\r\n", "\n").split("\n")
    section = None
    for i, line in enumerate(lines):
        if line.startswith("## "):
            section = line[3:].strip()
        if line.strip() != f"<!-- quick-start: {shell} -->":
            continue
        if section != "1. Install":
            fail(f"docs/quick-start.md's first {shell} block is under \"{section}\", not \"1. Install\"")
        if i + 1 >= len(lines) or not lines[i + 1].startswith("```"):
            fail(f"docs/quick-start.md:{i + 1}: the {shell} marker is not right above a fenced block")
        body = []
        for line2 in lines[i + 2:]:
            if line2.startswith("```"):
                if not body:
                    fail(f"docs/quick-start.md:{i + 1}: the {shell} block is empty")
                return "\n".join(body)
            body.append(line2)
        fail(f"docs/quick-start.md:{i + 1}: the {shell} block is never closed")
    fail(f"docs/quick-start.md marks no block <!-- quick-start: {shell} -->")


def inject_quick_start(page):
    for shell in ("sh", "powershell"):
        marker = f"<!--inject:quick-start:{shell}-->"
        if marker not in page:
            fail(f"homepage/index.html has no {marker}")
        page = page.replace(marker, html.escape(quick_start_block(shell), quote=False))
    return page


# -- the replay ---------------------------------------------------------------------------
#
# The hero is the quick start's session, drawn the way the apps draw a transcript (the frame
# header grammar of docs/design/frames.md) and paused on its approval, which is drawn with the
# desktop app's words for it (clients/gui/packages/client/src/calls.ts, ported below).

def call_headline(tool):
    if tool == "delegate":
        return "Hand work to a subagent?"
    if tool == "publish_artifact":
        return "Publish this?"
    if re.search(r"shell|bash|command|exec", tool, re.I):
        return "Run a command?"
    if re.search(r"write|edit|patch|apply", tool, re.I):
        return "Change a file?"
    if re.search(r"delete|remove|rm", tool, re.I):
        return "Delete a file?"
    if re.search(r"fetch|http|web|browse", tool, re.I):
        return "Open a web page?"
    return "Allow this action?"


def call_consequence(tool):
    # The replayed session is a laptop's (the quick start's).
    if re.search(r"shell|bash|command|exec", tool, re.I):
        return "The session wants to run this command. It runs on the laptop the session is on, not on the device you answer from."
    if re.search(r"write|edit|patch|apply", tool, re.I):
        return "The session wants to change a file in its workspace."
    if re.search(r"delete|remove|rm", tool, re.I):
        return "The session wants to delete a file from its workspace. This cannot be undone from here."
    return f"The session wants to use {tool}."


def call_scoped_label(tool):
    if re.search(r"shell|bash|command|exec", tool, re.I):
        return "Allow every command for this session"
    if re.search(r"write|edit|patch|apply", tool, re.I):
        return "Allow every file change for this session"
    return f"Allow {tool} for this session"


e = lambda text: html.escape(str(text), quote=False)


def tool_line(glyph, cls, name, args, tail=""):
    target = args.get("path") or args.get("command") or args.get("pattern") or ""
    tail = f' <span class="dim">&middot; {e(tail)}</span>' if tail else ""
    return f'<span class="{cls}" aria-hidden="true">{glyph}</span> <b>{e(name)}</b> {e(target)}{tail}'


def file_text(content):
    """The file a read_file result shows: the tool numbers each line ("1<tab>def add..."),
    and a file that ends in a newline gets one numbered empty line after its last."""
    lines = content.split("\n")
    if not all(re.match(r"\d+\t", line) for line in lines if line):
        return content
    lines = [line.split("\t", 1)[1] for line in lines if line]
    if lines and lines[-1] == "":
        lines.pop()
    return "".join(line + "\n" for line in lines)


def inject_replay(page):
    data = json.loads(REPLAY.read_text(encoding="utf-8"))
    files, items, pending, approval, refusal = {}, [], [], None, None
    for event in data["events"]:
        kind, body = event["type"], event.get("data", {})
        if kind == "session_created":
            items.append(("sys", f'<span class="g" aria-hidden="true">&middot;</span> session created as {e(body.get("profile", ""))}'))
        elif kind == "user_input":
            items.append(("you", f'<span class="g" aria-hidden="true">&gt;</span> {e(body["text"])}'))
        elif kind == "llm_response":
            for part in body.get("message", {}).get("content", []):
                if part.get("type") == "text" and part.get("text", "").strip():
                    items.append(("say", e(part["text"].strip())))
        elif kind == "tool_call_started":
            # Drawn as running (⋯) where it starts; finished (✓) once it completes.
            pending.append((body["name"], len(items)))
            items.append(("run", tool_line("&#8943;", "g", body["name"], body.get("args", {}))))
        elif kind == "tool_call_completed":
            name = body["name"]
            at = next((i for n, i in pending if n == name), None)
            if at is None:
                fail(f"{REPLAY.name}: {name} completes without starting")
            pending = [(n, i) for n, i in pending if i != at]
            args = next((ev["data"].get("args", {}) for ev in data["events"] if ev["type"] == "tool_call_started" and ev["data"]["name"] == name), {})
            content = body.get("content", "")
            if name == "read_file" and isinstance(content, str):
                content = file_text(content)
                files[args.get("path", "")] = content
                count = len(content.splitlines())
                tail = f"{count} line" + ("" if count == 1 else "s")
            else:
                tail = ""
            glyph, cls = ("&#10003;", "ok") if body.get("ok") else ("&#10007;", "bad")
            items[at] = ("tool", tool_line(glyph, cls, name, args, tail))
            refused = refused_by(content) if not body.get("ok") and isinstance(content, str) else None
            if refused:
                refusal = {"tool": name, "args": args, **refused}
        elif kind == "approval_requested":
            approval = body
    if refusal is None and approval is None:
        fail(f"{REPLAY.name} has neither a refused call nor an approval_requested: the replay pauses on one")

    played = "\n".join(
        f'<li class="ev {cls}" data-step="{n}">{text}</li>' for n, (cls, text) in enumerate(items, 1)
    )
    page = page.replace("<!--inject:replay-->", played)
    pause = draw_refusal(refusal, len(items) + 1) if refusal else draw_approval(approval, files, len(items) + 1)
    return page.replace("<!--inject:pause-->", pause)


# The harness's words for a call a per-tool rule refused (Troupe.Tool.describe/1 with
# {:denied_by_rule, tool, rule}): the rule, then whose it is.
REFUSED = re.compile(r"refused by the rule (?P<rule>(?:deny|ask) \S+?(?:\([^)]*\))?), from (?P<whose>[^.]+)\. It did not run\.")


def refused_by(content):
    m = REFUSED.search(content)
    return {"rule": m["rule"], "whose": m["whose"]} if m else None


def draw_refusal(body, step):
    args = body["args"]
    target = args.get("command") or args.get("path") or args.get("url") or ""
    return f"""<section class="approval refused" data-step="{step}" aria-labelledby="ask">
  <div class="ask-head">
    <span class="pill denied">refused</span>
  </div>
  <h2 id="ask">Refused by the harness itself.</h2>
  <p class="consequence">Nothing in the agent's own permissions stopped this call. A rule on its profile did, and no agent, repository or prompt can loosen that rule.</p>
  <div class="diff"><div class="fhead">{e(body["tool"])}</div><pre><span class="d">{e(target)}</span></pre></div>
  <div class="verdict">
    <p class="rule"><code>{e(body["rule"])}</code> from {e(body["whose"])}</p>
    <p>Nobody was asked. The harness checked the rule before the command ran, with no model call in it.</p>
  </div>
</section>"""


def draw_approval(body, files, step):
    tool = body["tool"]
    args = body.get("args", {})
    evidence = ""
    if "old_string" in args and args.get("path") in files:
        before = files[args["path"]]
        after = before.replace(args["old_string"], args["new_string"], 1)
        rows, added, removed = [], 0, 0
        for line in list(difflib.unified_diff(before.splitlines(), after.splitlines(), lineterm="", n=3))[2:]:
            if line.startswith("@@"):
                continue
            mark, text = line[:1], line[1:]
            if mark == "+":
                added += 1
                rows.append(f'<span class="a"><i aria-hidden="true">+ </i>{e(text)}</span>')
            elif mark == "-":
                removed += 1
                rows.append(f'<span class="d"><i aria-hidden="true">&minus; </i>{e(text)}</span>')
            else:
                rows.append(f'<span><i aria-hidden="true">  </i>{e(text)}</span>')
        evidence = (
            f'<div class="diff"><div class="fhead">diff &middot; {e(args["path"])} '
            f'<span class="add">+{added}</span> <span class="del">&minus;{removed}</span></div>'
            f'<pre>{"".join(rows)}</pre></div>'
        )
    elif "command" in args:
        evidence = f'<div class="diff"><pre>{e(args["command"])}</pre></div>'
    return f"""<section class="approval" data-step="{step}" aria-labelledby="ask">
  <div class="ask-head">
    <span class="pill waiting"><svg class="eye" viewBox="0 0 16 16" aria-hidden="true"><path d="M1.6 8 Q8 2.4 14.4 8 Q8 13.6 1.6 8 Z" fill="currentColor"/><circle cx="8" cy="8" r="2.4" fill="var(--waiting-solid)"/></svg>waiting for you</span>
  </div>
  <h2 id="ask">{e(call_headline(tool))}</h2>
  <p class="consequence">{e(call_consequence(tool))}</p>
  {evidence}
  <div class="answers">
    <span class="answer allow">Allow once</span>
    <span class="answer deny"><svg class="eye" viewBox="0 0 16 16" aria-hidden="true"><path class="i-line" d="M1.6 8 Q8 2.4 14.4 8 Q8 13.6 1.6 8 Z" fill="none" stroke="currentColor"/><path class="i-mark" d="M5 8 L11 8" stroke="currentColor" stroke-linecap="round"/></svg>Deny</span>
    <span class="answer scoped">{e(call_scoped_label(tool))}</span>
  </div>
</section>"""


if __name__ == "__main__":
    main()
