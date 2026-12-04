// The install card on the Notifications page (troupe #1420): the browser build as an app of
// its own on this phone or computer, above what it is told with the app closed. Drawn in a
// browser that offers to install it, in iOS Safari, and in the installed app; nowhere else,
// and never in the desktop shell (`install.ts`).

import { useState } from "react";
import type { JSX } from "react";
import { errorText } from "@troupe/client";
import { onAPhone, useInstall } from "../install";

export function InstallCard(): JSX.Element | null {
  const { state, install } = useInstall();
  const [said, setSaid] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  if (!state && !said) return null;
  const phone = onAPhone();
  return (
    <section className="notify install">
      <h2 className="screen">{phone ? "The app on this phone" : "The app on this computer"}</h2>
      {state === "installed" && <p className="note">Installed on this device.</p>}
      {state === "prompt" && (
        <div className="options">
          <button
            type="button"
            className="option"
            disabled={busy}
            onClick={() => {
              setBusy(true);
              setSaid(null);
              install()
                .then(
                  (outcome) => setSaid(outcome === "dismissed" ? "Not installed. The browser's menu installs it too, whenever you like." : null),
                  (e: unknown) => setSaid(`It was not installed: ${errorText(e)}.`),
                )
                .finally(() => setBusy(false));
            }}
          >
            <span className="label">Install Troupe</span>
            <span className="consequence">
              {phone ? "An icon on your home screen" : "An icon and a window of its own"}, without the browser around it, counting the sessions waiting for you.
            </span>
          </button>
        </div>
      )}
      {state === "steps" && (
        <p className="note">
          Two steps in Safari: tap Share, then Add to Home Screen. Troupe opens from that icon as an app, and only there can an iPhone tell you of a session with the app
          closed.
        </p>
      )}
      {said && state !== "installed" && <p className="note">{said}</p>}
    </section>
  );
}
