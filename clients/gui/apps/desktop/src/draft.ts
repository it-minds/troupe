// What the app needs to know to keep a screen the person has changed: the daemon becoming
// ready remounts the screen on show unless it holds a draft. A text field or a select
// says so by the `input` and `change` events the app hears; a button that fills or
// chooses fires neither, so it says so itself by this callback. Not for a click that only
// opens a dialog or a help panel, which changes nothing the person would lose.

import { createContext, useContext } from "react";

/** Marks the screen on show as changed by a control the app cannot hear. */
export const DraftContext = createContext<() => void>(() => {});

/** The callback a button that fills or chooses calls, beside the change it makes. */
export function useMarkDraft(): () => void {
  return useContext(DraftContext);
}
