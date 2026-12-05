defmodule Troupe.Plane.Web.Diagrams do
  @moduledoc """
  The one drawing on the plane's front page: the plane and the pods.

  It is the homepage's drawing of the same thing (`homepage/index.html`, "The plane and
  the pods"), copied rather than redrawn, because two different pictures of where a
  session runs is one more than a reader can trust. The plane's image is built without
  `homepage/`, so the copy is here; `front_page_assets_test.exs` compares the two and
  fails when they part.

  Hand-written SVG and no diagram library: the root of a plane should render on a network
  that can reach the plane and nothing else. Every fill and stroke is a class whose rule
  is a token in `Troupe.Plane.Web.Page.css/0`; the masks and arrowheads it names are the
  symbols in the shell's `<svg class="defs">`, the homepage's too.
  """

  @plane_and_pods ~S"""
    <svg class="dg" viewBox="0 0 1120 580" role="img" aria-label="You ask the plane for a session; the operator spawns pods per profile; then the session runs between you and the pod directly, and the plane never reads it. On your laptop, troupe-daemon runs the same harness; a laptop session offered for steering passes through the plane unsealed, and the plane keeps none of it.">
    <rect class="s-frame" x="330.5" y="24.5" width="780" height="360"/>
    <text class="d-micro" x="1110" y="16" text-anchor="end">YOUR CLUSTER</text>
    <rect class="s-panel" x="360.5" y="48.5" width="400" height="104"/>
    <text class="d-micro f-run" x="380" y="74">THE PLANE</text>
    <text class="d-head" x="380" y="104">troupe-plane</text>
    <text class="d-note" x="380" y="132">Who you are · which profile · where it runs · what it cost</text>
    <path class="s-line" d="M560 153 V208" marker-end="url(#arrow)"/>
    <text class="d-micro" x="572" y="186">PROFILES</text>
    <rect class="s-panel" x="360.5" y="212.5" width="400" height="96"/>
    <text class="d-head" x="380" y="246">troupe-operator</text>
    <text class="d-note" x="380" y="272">Turns a profile into a set of pods, and a policy</text>
    <text class="d-note" x="380" y="290">into what they may do.</text>
    
    <path class="s-dash-line" d="M761 90 H854" marker-end="url(#arrow)"/>
    <text class="d-micro" x="772" y="80">ACTIVATE</text>
    <path class="s-line" d="M761 262 H820 V112 H854" marker-end="url(#arrow)"/>
    <path class="s-line" d="M820 262 V270 H854" marker-end="url(#arrow)"/>
    <text class="d-micro f-pri" x="772" y="292">2 · SPAWN</text>
    
    <text class="d-micro" x="860" y="62">PROFILE · BUILD</text>
    <rect class="s-panel" x="860.5" y="72.5" width="64" height="64"/><use href="#mask-hollow" x="876" y="88" width="32" height="32" class="run"/>
    <rect class="s-panel" x="940.5" y="72.5" width="64" height="64"/><use href="#mask-hollow" x="956" y="88" width="32" height="32" class="run"/>
    <rect class="s-asleep" x="1020.5" y="72.5" width="64" height="64"/><use href="#mask-hollow" x="1036" y="88" width="32" height="32" class="dorm"/>
    <text class="d-micro" x="860" y="156">POD · POD · ASLEEP</text>
    <text class="d-micro" x="860" y="228">PROFILE · REVIEW</text>
    <rect class="s-panel" x="860.5" y="238.5" width="64" height="64"/><use href="#mask-hollow" x="876" y="254" width="32" height="32" class="run"/>
    <rect class="s-panel" x="940.5" y="238.5" width="64" height="64"/><use href="#mask-hollow" x="956" y="254" width="32" height="32" class="run"/>
    <text class="d-micro" x="860" y="322">POD · POD</text>
    
    <rect class="s-panel" x="10.5" y="200.5" width="290" height="104"/>
    <circle class="s-ring" cx="48" cy="240" r="20"/>
    <text class="d-micro f-pri" x="48" y="244" text-anchor="middle">AB</text>
    <text class="d-head" x="80" y="244">You</text>
    <text class="d-micro" x="80" y="270">TUI · APP · A SCRIPT</text>
    <text class="d-micro" x="80" y="288">OR ANOTHER AGENT</text>
    <path class="s-dash-line" d="M301 230 H316 V90 H355" marker-end="url(#arrow)"/>
    <text class="d-micro f-pri" x="308" y="168" text-anchor="end">1 · ASK</text>
    <text class="d-code f-sec" x="308" y="186" text-anchor="end">sign in, a session please</text>
    
    <path class="s-session" d="M150 305 V420 H972 V310" marker-end="url(#arrow-run)"/>
    <text class="d-micro f-run" x="540" y="410" text-anchor="middle">3 · THE SESSION, DIRECTLY. THE PLANE NEVER READS IT.</text>
    
    <rect class="s-panel" x="10.5" y="460.5" width="1099" height="108"/>
    <rect class="s-localmark" x="10" y="460" width="3" height="109"/>
    <text class="d-micro f-local" x="32" y="484">THIS MACHINE</text>
    <text class="d-head" x="32" y="512">troupe-daemon</text>
    <text class="d-note" x="32" y="536">The same harness on your laptop. A private session never touches a pod.</text>
    <text class="d-note" x="32" y="558">Offered for steering, what it says passes through the plane unsealed, and the plane keeps none of it.</text>
    </svg>
  """

  @doc "The plane and the pods, as the homepage draws it."
  @spec plane_and_pods() :: String.t()
  def plane_and_pods, do: @plane_and_pods
end
