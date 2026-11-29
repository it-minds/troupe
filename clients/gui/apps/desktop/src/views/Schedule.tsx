// When a trigger runs, as a person chooses it: every day, every weekday, every week on a
// day, every month, at an hour in UTC, or a cron of their own. The proposal's card and the
// form for a trigger of one's own (troupe #1281) offer the same choices.

import type { JSX } from "react";
import { SCHEDULE_CHOICES, WEEKDAYS, cronOf } from "@troupe/client";
import type { ScheduleChoice, ScheduleEvery } from "@troupe/client";

const HOURS = Array.from({ length: 24 }, (_, h) => h);

export function ScheduleChooser({ schedule, onChange }: { schedule: ScheduleChoice; onChange: (next: ScheduleChoice) => void }): JSX.Element {
  const every = (to: ScheduleEvery): void => onChange({ ...schedule, every: to, cron: to === "custom" ? cronOf(schedule) : schedule.cron });
  return (
    <fieldset className="proposal-schedule">
      <legend>When</legend>
      <select aria-label="How often" value={schedule.every} onChange={(e) => every(e.target.value as ScheduleEvery)}>
        {SCHEDULE_CHOICES.map((c) => (
          <option key={c.every} value={c.every}>
            {c.label}
          </option>
        ))}
      </select>
      {schedule.every === "weekly" && (
        <select aria-label="On" value={schedule.day} onChange={(e) => onChange({ ...schedule, day: Number(e.target.value) })}>
          {WEEKDAYS.map((d, i) => (
            <option key={d} value={i}>
              on {d}
            </option>
          ))}
        </select>
      )}
      {schedule.every === "custom" ? (
        <input aria-label="Schedule, five fields of cron, UTC" value={schedule.cron} onChange={(e) => onChange({ ...schedule, cron: e.target.value })} spellCheck={false} />
      ) : (
        <select aria-label="At" value={schedule.hour} onChange={(e) => onChange({ ...schedule, hour: Number(e.target.value) })}>
          {HOURS.map((h) => (
            <option key={h} value={h}>
              at {String(h).padStart(2, "0")}:00 UTC
            </option>
          ))}
        </select>
      )}
    </fieldset>
  );
}
