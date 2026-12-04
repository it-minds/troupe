// Where the documentation is, for the two places the app links to it: the launcher and the
// end of the first run. The plane the app is signed in to says (`plane.docs` in its
// discovery document), so an organisation that runs its own plane points people at its own
// copy; with no plane, or one that does not say, it is the public site.

import { useEffect, useState } from "react";
import { PUBLIC_DOCS_URL, PlaneClient, docsOf } from "@troupe/client";
import { shell } from "../shell";

/** The documentation, in the browser: a webview does nothing useful with a plain link. */
export function openDocs(url: string): void {
  const external = shell()?.openExternal;
  if (external) void external(url);
  else globalThis.open?.(url, "_blank", "noopener,noreferrer");
}

/**
 * The documentation for the plane at `planeUrl`, which is not signed in to yet (the first
 * run's end): the public site until the plane has answered, and again if it does not.
 * `null` is a plane that says it has none.
 */
export function useDocsOf(planeUrl: string | null): string | null {
  const [docs, setDocs] = useState<string | null>(PUBLIC_DOCS_URL);
  useEffect(() => {
    setDocs(PUBLIC_DOCS_URL);
    if (!planeUrl) return;
    let live = true;
    new PlaneClient(planeUrl).discover().then(
      (d) => live && setDocs(docsOf(d)),
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [planeUrl]);
  return docs;
}
