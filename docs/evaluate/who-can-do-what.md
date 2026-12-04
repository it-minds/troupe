# Who can do what

Troupe assigns no roles of its own. People and their groups come from your identity
provider, and a person signs in there, never at the plane.

## Administrators

- A **platform admin** is a member of the group the plane's settings name, and sees every
  team. Worker profiles, which teams may use them, the platform's budget and each person's
  cap are theirs, and so is allowing a team onto a machine without the cluster's
  guarantees.
- A **team admin** is named per team and sees only the teams they administer. They set
  their team's budget within the platform's ceilings, its idle timeout, its retention, and
  whether members may steer its sessions.
- A **service principal** is a team's credential for work nobody starts by hand. It may
  create and steer sessions on its profiles, and calls no admin method.

## Sessions

Access to a session is separate from administration. The owner may do everything,
including erase. A collaborator has `control`: steering, answering approvals, cancelling a
turn. A viewer has `observe`: following and reading. On a team's session a member gets
either, as the team's setting says. A pod checks access at every command, so a revoked
role holds at the next one. Anyone with control can answer an approval; the first answer
wins, and everyone is told who gave it.

## What administrators cannot read

No role can read session content, and no admin method returns what a session said. The
plane holds who, which profile, which state and what it cost. One exception: while the
owner of a private session offers it for steering, what it says passes through the plane
unsealed, and the plane keeps none of it. The audit trail records administrative changes;
who approved each tool call is in the session's own log, which administrators cannot read
either.

## Break-glass

When the identity provider cannot let anyone in, a token kept in a Secret can be exchanged
for a short-lived plane token. It administers and nothing else, cannot read a session, and
each use is audited. It is off until the deployment names that Secret.

## Reference

- [Roles and permissions](../admin/roles-and-permissions.md)
- [Break-glass](../admin/roles-and-permissions.md#4-break-glass)
- [Session roles and scopes](../admin/roles-and-permissions.md#5-session-roles-and-scopes)
- [What it never does](../admin/security.md#what-it-never-does)
- [Sessions: approvals](../user/sessions.md#approvals)
