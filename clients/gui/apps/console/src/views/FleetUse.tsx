// How a profile's pods were used, on its page: the plane's record of a row a minute
// (`admin.fleet.history`) over the last day, week or thirty days. A line of the sessions
// running against the places the pods had, then what the period comes to (peak and typical
// sessions, the time at the ceiling, pod-hours, session-hours, how full the pods were, how
// long sessions took to start and to find a place) and a pod's memory and CPU by how many
// sessions it held, which is what a size class's requests and its sessions per pod are set
// from. The plane keeps the record for the days its setting `fleet_history_days` says; no
// person, session or team is in it.

import { useState } from "react";
import type { JSX } from "react";
import { bytes, durationWords } from "@troupe/client";
import type { FleetBySessions, FleetHistory, FleetMinute } from "@troupe/client";
import { useConsole, useLoad } from "../console";
import { Empty, Fields, Loaded, Region, count } from "./bits";

const DAY_MS = 86_400_000;

/** The periods a person may pick, the shortest first. */
export const PERIODS = [
  { key: "day", label: "Last day", ms: DAY_MS },
  { key: "week", label: "Last 7 days", ms: 7 * DAY_MS },
  { key: "month", label: "Last 30 days", ms: 30 * DAY_MS },
] as const;

type Period = (typeof PERIODS)[number];

export function FleetUse({ name }: { name: string }): JSX.Element {
  const { admin } = useConsole();
  const [period, setPeriod] = useState<Period>(PERIODS[0]);
  const [load, reload] = useLoad(() => {
    const to = new Date();
    return admin.fleetHistory(name, new Date(to.getTime() - period.ms).toISOString(), to.toISOString());
  }, [admin, name, period]);

  return (
    <>
      <Region>How it was used</Region>
      <div className="fleet-periods" role="group" aria-label="Period">
        {PERIODS.map((p) => (
          <button key={p.key} type="button" className="chip" aria-pressed={p.key === period.key} onClick={() => setPeriod(p)}>
            {p.label}
          </button>
        ))}
      </div>
      <Loaded load={load} what={`how ${name} was used`} retry={reload}>
        {(history: FleetHistory) => <Record history={history} period={period} />}
      </Loaded>
    </>
  );
}

function Record({ history, period }: { history: FleetHistory; period: Period }): JSX.Element {
  const s = history.summary;
  const kept = `The plane keeps a row a minute for ${count(history.kept_days, "day")} (the setting fleet_history_days); each figure is the most seen in its minute.`;
  if (s.minutes === 0) {
    return (
      <Empty title={`Nothing recorded in the ${period.label.toLowerCase()}`}>
        {kept} None is in this period: the plane was not running, or the profile is newer.
      </Empty>
    );
  }
  const ceiling = lastCeiling(history.minutes);
  return (
    <div className="fleet-use">
      <Spark minutes={history.minutes} />
      <p className="hint">
        Sessions running (the solid line) against the places the pods had (the dashed line)
        {history.step_minutes > 1 ? `, each point the most in ${history.step_minutes} minutes` : ", a point a minute"}. {kept}
      </p>
      <Fields
        rows={[
          ["Sessions at once", `${s.peak_active} at most, ${s.typical_active} typically`],
          ["With a turn running", `${s.peak_turns} at most, ${s.typical_turns} typically; ${s.turn_hours} turn-hours`],
          ["At its ceiling", ceiling === null ? "No ceiling is set." : `${durationWords(s.minutes_at_ceiling * 60_000, "long")} of ${durationWords(s.minutes * 60_000, "long")} at ${ceiling} at once`],
          ["Pods", `${s.peak_pods} at most; ${s.pod_hours} pod-hours`],
          ["Sessions", `${s.session_hours} session-hours`],
          ["How full the pods were", s.fill === null ? "No pod had a place." : `${Math.round(s.fill * 100)} % of their places, on average`],
          ["Started at once", s.starts === 0 ? "None." : `${count(s.starts, "session")}, typically in ${durationWords(s.start_ms_typical)}, at most ${durationWords(s.start_ms_max)}`],
          ["Waited for a place", s.waits === 0 ? "None." : `${count(s.waits, "session")}, typically ${durationWords(s.wait_ms_typical)}, at most ${durationWords(s.wait_ms_max)}`],
          ["Refused at the ceiling", s.refused === 0 ? "None." : count(s.refused, "session")],
          ["Scaled", `${count(s.scale_ups, "time")} up, ${count(s.scale_downs, "time")} down`],
        ]}
      />
      <BySessions rows={history.by_sessions} />
    </div>
  );
}

/** The ceiling the period ended with, or none. */
function lastCeiling(minutes: FleetMinute[]): number | null {
  for (let i = minutes.length - 1; i >= 0; i--) {
    const c = minutes[i]!.ceiling;
    if (c !== null) return c;
  }
  return null;
}

/** Sessions running and places had, one point a step, on one scale. */
function Spark({ minutes }: { minutes: FleetMinute[] }): JSX.Element {
  const width = Math.max(minutes.length - 1, 1);
  const top = Math.max(1, ...minutes.map((m) => Math.max(m.active, m.capacity)));
  const y = (n: number) => (40 - (n / top) * 38 - 1).toFixed(2);
  const line = (pick: (m: FleetMinute) => number) => minutes.map((m, i) => `${i},${y(pick(m))}`).join(" ");
  const peak = Math.max(...minutes.map((m) => m.active));
  return (
    <svg className="fleet-spark" viewBox={`0 0 ${width} 40`} preserveAspectRatio="none" role="img" aria-label={`Sessions running, at most ${peak}, against at most ${top} places`}>
      <polyline className="places" points={line((m) => m.capacity)} vectorEffect="non-scaling-stroke" />
      <polyline className="running" points={line((m) => m.active)} vectorEffect="non-scaling-stroke" />
    </svg>
  );
}

/** A pod's memory and CPU by the sessions on it, as its cgroup said. */
function BySessions({ rows }: { rows: FleetBySessions[] }): JSX.Element {
  if (rows.length === 0) return <p className="hint">No pod ran in this period.</p>;
  const reported = rows.some((r) => r.memory_bytes_peak !== null || r.cpu_millicores_peak !== null);
  return (
    <>
      <h3>A pod's memory and CPU by the sessions on it</h3>
      {!reported && <p className="hint">Its pods reported no memory or CPU: a worker reads them from its container's cgroup v2 files, and a machine without them says nothing.</p>}
      <div className="scroll">
        <table>
          <thead>
            <tr>
              <th className="num">Sessions on a pod</th>
              <th className="num">Pod-minutes</th>
              <th className="num">Memory, typically</th>
              <th className="num">Memory, at most</th>
              <th className="num">CPU, typically</th>
              <th className="num">CPU, at most</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.sessions}>
                <td className="num">{r.sessions}</td>
                <td className="num">{r.pod_minutes}</td>
                <td className="num">{r.memory_bytes_typical === null ? "—" : bytes(r.memory_bytes_typical)}</td>
                <td className="num">{r.memory_bytes_peak === null ? "—" : bytes(r.memory_bytes_peak)}</td>
                <td className="num">{cores(r.cpu_millicores_typical)}</td>
                <td className="num">{cores(r.cpu_millicores_peak)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </>
  );
}

/** Thousandths of a core, as cores: `0.35 cores`. */
function cores(millicores: number | null): string {
  if (millicores === null) return "—";
  const n = Math.round(millicores / 10) / 100;
  return `${n} ${n === 1 ? "core" : "cores"}`;
}
