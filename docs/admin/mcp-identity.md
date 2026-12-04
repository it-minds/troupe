# How a profile's MCP calls carry identity

A profile that calls an MCP server as itself
([a profile's options](profile-options.md#calling-an-mcp-server-as-the-profile) say what
the identity is and what its assertion carries) has two things to set up here: the key it
signs its client assertions with, and, for a server that wants to know whom a call is for,
the assertion that names the person.

## A profile's own key

The examples use the server `jira` and the worker namespace `troupe-w-dev`.

### Setting one up

1. Make a key and a certificate for the profile's client (or have your PKI issue one), and
   work out the thumbprint: base64url, without padding, of the SHA-256 of the certificate
   in DER. The 64 hex digits `openssl x509 -fingerprint -sha256` prints are taken too.

   ```sh
   openssl req -x509 -newkey rsa:2048 -nodes -keyout jira.key -out jira.crt \
     -days 365 -subj "/CN=troupe-w-dev jira"
   openssl x509 -in jira.crt -outform DER | openssl dgst -sha256 -binary \
     | basenc --base64url | tr -d '='
   ```

2. Import the key into transit under a name that starts with the profile's worker
   namespace and a dot, then delete every copy of `jira.key`. `bao transit import` wraps the
   key for you; it is not exportable from then on.

   ```sh
   openssl pkcs8 -topk8 -nocrypt -in jira.key -outform DER | base64 -w0 > jira.key.b64
   bao transit import transit/keys/troupe-w-dev.jira @jira.key.b64 type=rsa-2048
   shred -u jira.key jira.key.b64
   ```

3. Register `jira.crt` with the identity provider as the client's credential, and grant the
   client the server's roles or scopes.

4. Write the identity on the profile, with `keyVersion: 1` and the thumbprint. The pods
   read it from a file ([§2](profiles-and-policy.md#2-what-the-operator-creates)) and use it from their next
   token, with no restart.

The pods need leave to sign with the key: attach the policy `Troupe.KMS.Policy.mcp_identity/2`
renders, which lets a pod sign with the keys named after its own namespace and nothing
else, to the Kubernetes-auth role they log in with
([roles and permissions §8](roles-and-permissions.md#8-openbao-policies)).

### Rotating

Make the new key and certificate as in step 1, register the new certificate beside the old
one, and import the key as the next version of the same transit key:

```sh
bao transit import-version transit/keys/troupe-w-dev.jira @jira-2.key.b64
```

Then change `keyVersion` and `certificateThumbprint` on the profile in one change. A worker
signs with the pinned version until it reads the new pair, then gets its next token with
the new key; there is no gap, because the identity provider holds both certificates.
Remove the old certificate once the old tokens have run out, an hour later. With no
`keyVersion` a worker signs with the latest version, so an import before the profile names
the new thumbprint fails token requests in between.

## Naming the person behind a call

A profile that calls an MCP server as itself ([client credentials](profile-options.md#calling-an-mcp-server-as-the-profile))
is one caller to that server, whoever's turn the call is in. Turned on for a server, each
call in a turn with a person or a team behind it also carries an assertion of whom the
turn is for, which the plane signs. The server can then show the profile only what that
person may see, and record them. This page is for the people who run such a server, and
for the administrator who turns it on.

### Turning it on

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

### What the server receives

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

### Signing and rotation

The plane signs with its transit key `troupe-session-tokens`, the key its session tokens
use, and the JWKS publishes every version of it. Fetch the JWKS again when a `kid` is not
in your copy. Rotating that key (`bao write -f transit/keys/troupe-session-tokens/rotate`)
signs new assertions with the new version at once; do not trim the old versions
(`transit/keys/troupe-session-tokens/trim`) for at least ten minutes, so assertions already
handed out still verify.

The plane records each assertion it signs in the audit trail as `mcp.acting_for` under the
server, with whom it names, and never the assertion.
