// Keeping the reader's place while something is drawn above it (troupe #1182): a page of a
// session's history goes in at the top of the transcript, or the turns drawn around the
// reader move as they scroll (troupe #1192), and what was on screen before stays where it
// was, not pushed down or pulled up by what changed above it.

/**
 * Note where the first of `container`'s children still on screen is, and give back what puts
 * it there again once more has been drawn above it: the container scrolled by however far
 * that child moved. A child matching `through` (a turn, which has no box of its own) is
 * looked into, its own children standing in its place. Children matching `ignore` (the
 * control that asked for the page, which stays first, and the room kept for turns not
 * drawn) hold no place. Nothing on screen, or a child gone by then, moves nothing.
 */
export function holdPlace(container: HTMLElement | null, ignore = ".earlier-more, .window-gap", through = ".turn-group"): () => void {
  if (!container) return () => undefined;
  const top = container.getBoundingClientRect().top;
  const items = [...container.children].flatMap((c) => (c.matches(through) ? [...c.children] : [c]));
  const first = items.find((c) => !c.matches(ignore) && c.getBoundingClientRect().bottom > top);
  if (!first) return () => undefined;
  const was = first.getBoundingClientRect().top - top;
  return () => {
    if (!first.isConnected) return;
    const moved = first.getBoundingClientRect().top - container.getBoundingClientRect().top - was;
    if (moved !== 0) container.scrollTop += moved;
  };
}
