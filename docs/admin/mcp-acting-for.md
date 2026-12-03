# Naming the person behind a system's MCP call

A profile that calls an MCP server as itself ([client credentials](profile-options.md#calling-an-mcp-server-as-the-profile))
is one caller to that server, whoever's turn the call is in. Turned on for a server, each
call in a turn with a person or a team behind it also carries an assertion of whom the
turn is for, which the plane signs. The server can then show the profile only what that
person may see, and record them. This page is for the people who run such a server, and
for the administrator who turns it on.

## Turning it on

Per server, on the profile, for a server it calls with `credentialMode: client_credentials`:

```yaml
spec:
  mcpServers:
    - name: chat
      url: https://chat.example.com/mcp
      credentialMode: client_credentials
      actingFor: true
  mcpIdentities:
    - server: chat
      subject: sys-dev          # what the assertion's act names
      # clientId, transitKey, certificateThumbprint as for any identity
```

Or in a bundle, `"acting_for": true` beside `"credential_mode": "client_credentials"`. In the
console it is the server's switch **Name the person behind the turn**, offered on such a server. On a server called
any other way it names nobody: a bundle that says so is refused, and a profile that says so
is reported in `identity_problems`. Off is the default.

## What the server receives

Next to the profile's `Authorization: Bearer` token, a header `X-Acting-For-Assertion`
holding a JWT:

| Claim | Value |
|---|---|
| `iss` | the plane's base URL (`TROUPE_BASE_URL`), as `https://troupe.example.com` |
| `aud` | the server's URL exactly as the profile names it |
| `act` | the identity's `subject` (its `clientId` when it has none): the same name the bearer token's subject carries |
| `sub`, `email`, `preferred_username` | the person, as the identity provider knows them; absent for a team |
| `groups` | the person's groups at the identity provider, or for a team, the groups the team draws its members from |
| `src` | `{"kind": "session"}` or `{"kind": "trigger", "name": "<trigger>"}` |
| `iat`, `nbf`, `exp`, `jti` | ten minutes' life; a fresh id each |

The header is `alg` `ES256` with a `kid`. Verify it against the plane's JWKS at
`<iss>/.well-known/jwks.json`, check `iss` against the plane you trust, `aud` against your
own URL, and `act` against the subject of the bearer token on the same request. Then answer
as the system narrowed to the person, never widened: what neither may see stays out.

**Who is named.** The person whose input started the turn, where they may steer the
session; otherwise the session's owner. A trigger's run names its owner for an own
trigger, and the team, by its groups and with no `sub`, for a team trigger. A sub-agent's
call names its turn's. A person the identity provider has deactivated is refused, and the
call with them.

**No header** means nobody can be named: a run a repository trigger started, a session a
service principal owns, a team with no linked group, or an administrator's test call from
the console. Answer it as the system alone, as you would a profile that has not turned this
on.

**Reuse and refusal.** A pod reuses one assertion per server and person until a minute
before it expires. Refuse one with `403` and a body that says
`X-Acting-For-Assertion header was refused: <reason>`; when the reason says it expired, the
pod gets a new one and tries once more. Any other reason fails the call: it is never made
again without the header.

## Keys and rotation

The plane signs with its transit key `troupe-session-tokens`, the key its session tokens
use, and the JWKS publishes every version of it. Fetch the JWKS again when a `kid` is not
in your copy. Rotating that key (`bao write -f transit/keys/troupe-session-tokens/rotate`)
signs new assertions with the new version at once; do not trim the old versions
(`transit/keys/troupe-session-tokens/trim`) for at least ten minutes, so assertions already
handed out still verify.

The plane records each assertion it signs in the audit trail as `mcp.acting_for` under the
server, with whom it names, and never the assertion.
