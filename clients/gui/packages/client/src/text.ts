// Taking characters off the ends of a text by walking over them, never by a pattern: a
// pattern such as `/\/+$/` tries the run from every place it starts, so a long run of them
// that does not reach the end, in an address or a message from the plane, the daemon, a link
// or the person, takes time in the square of its length.

/** The text without any of `chars` at its end: `trimEnd("https://plane/", "/")` is `https://plane`. */
export function trimEnd(text: string, chars: string): string {
  let end = text.length;
  while (end > 0 && chars.includes(text[end - 1]!)) end--;
  return text.slice(0, end);
}

/** The characters that end a line, as a pattern's `.` and `$` count them. */
export const LINE_ENDS = "\n\r  ";

/** Where the text's last line starts: just past its last line break, or 0. */
export function lastLineStart(text: string): number {
  let start = text.length;
  while (start > 0 && !LINE_ENDS.includes(text[start - 1]!)) start--;
  return start;
}
