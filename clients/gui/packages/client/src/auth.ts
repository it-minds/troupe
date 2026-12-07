// Signing in, and staying signed in.
//
// Two credentials, with different lifetimes and different homes. The identity
// provider's *refresh token* is the long-lived one and the only thing that is
// persisted: in the operating system's credential store when a desktop shell provides
// one, in memory otherwise. The plane token it buys lasts fifteen minutes at most, and
// the pod tokens the plane mints last less; neither is ever written down.
//
// Providers rotate the refresh token on every use, so the new one replaces the old one
// the moment it arrives — a rotation that is not persisted is a sign-in lost.
//
// The break-glass session is the one exception to both: it holds a plane token the plane
// minted for its break-glass token, with no refresh token behind it and nothing written
// down. It is the way in on the day the identity provider signs nobody in, so it leans on
// the provider for nothing, and it ends when its token does, so a door opened in a hurry
// does not stay open.

import { PlaneClient, PlaneHttpError } from "./plane.js";
import type { BreakGlassAnswer, DeviceAuthorization, Discovery, IdpTokens, PlaneCredential } from "./plane.js";
import { beginRedirect, completeRedirect, hasRedirectAnswer, scrubRedirect } from "./pkce.js";
import type { BeginRedirectOptions } from "./pkce.js";
import { trimEnd } from "./text.js";
import { errorText } from "./words.js";

/** Where the refresh token lives. The default keeps it in memory and nowhere else. */
export interface TokenStore {
  read(key: string): Promise<string | null>;
  write(key: string, value: string): Promise<void>;
  clear(key: string): Promise<void>;
  /**
   * Run `f` while nothing else that shares this store refreshes the key's token: a store
   * other programs read and rotate too, as the desktop app's shared sign-in is, holds a
   * lock they honour across processes. A store nothing else shares needs none.
   */
  lock?<T>(key: string, f: () => Promise<T>): Promise<T>;
}

export function memoryTokenStore(): TokenStore {
  const held = new Map<string, string>();
  return {
    read: async (k) => held.get(k) ?? null,
    write: async (k, v) => void held.set(k, v),
    clear: async (k) => void held.delete(k),
  };
}

/**
 * `localStorage`, for a browser build with no shell behind it.
 *
 * This is the weakest of the stores and the only one a plain browser can offer: it is
 * readable by script on the same origin. It is the reason the browser build says on the
 * connect screen that it is a browser, and the reason the desktop shell exists.
 */
export function webTokenStore(prefix = "troupe.auth."): TokenStore {
  return {
    async read(k) {
      try {
        return globalThis.localStorage?.getItem(prefix + k) ?? null;
      } catch {
        return null; // private mode, or storage disabled
      }
    },
    async write(k, v) {
      try {
        globalThis.localStorage?.setItem(prefix + k, v);
      } catch {
        /* nothing to do: the session simply will not survive a relaunch */
      }
    },
    async clear(k) {
      try {
        globalThis.localStorage?.removeItem(prefix + k);
      } catch {
        /* as above */
      }
    },
  };
}

export interface SignInProgress {
  /** Show these to the person and wait. */
  onDeviceCode?: (auth: DeviceAuthorization) => void;
  onStatus?: (message: string) => void;
}

/**
 * Which planes this origin has had an answer from, ever. A page that has been answered
 * once is not being refused by the plane's allowlist, so the allowlist is not named to it
 * again. The default keeps the marks in `localStorage`; a store that cannot be read is a
 * plane never reached, which only means the allowlist may be named when it need not be.
 */
export interface ReachedMarks {
  has(planeUrl: string): boolean;
  mark(planeUrl: string): void;
}

export function webReachedMarks(prefix = "troupe.reached."): ReachedMarks {
  // Outside a browser there is no origin to be refused, and nothing to keep the marks in.
  const storage = (): Storage | null => (currentOrigin() ? (globalThis.localStorage ?? null) : null);
  return {
    has(planeUrl) {
      try {
        return storage()?.getItem(prefix + planeUrl) === "1";
      } catch {
        return false; // private mode, or storage disabled
      }
    },
    mark(planeUrl) {
      try {
        storage()?.setItem(prefix + planeUrl, "1");
      } catch {
        /* the allowlist may be named once more than it needs to be */
      }
    },
  };
}

export function memoryReachedMarks(): ReachedMarks {
  const held = new Set<string>();
  return { has: (u) => held.has(u), mark: (u) => void held.add(u) };
}

/** What a caller knows about a plane that has stopped answering. */
export interface UnreachableContext {
  /** This session had an answer from the plane before this call failed. */
  reached?: boolean;
  /** This origin has had an answer from this plane at some time, in any session. */
  reachedBefore?: boolean;
}

/**
 * The plane did not answer: `fetch` failed before there was a response. A browser tells
 * the page nothing about why — a plane that is down, an address mistyped and a
 * cross-origin request the plane's allowlist refused all look the same from here — so
 * the sentence says what is known and what a person can do. The allowlist is named only
 * where it can be the reason: the page is on another origin than the plane, and has never
 * had an answer from it.
 */
export class PlaneUnreachableError extends Error {
  readonly planeUrl: string;
  readonly origin: string | null;
  /** This session had reached the plane before; it stopped answering since. */
  readonly reached: boolean;

  constructor(planeUrl: string, origin: string | null, cause: unknown, context: UnreachableContext = {}) {
    const reached = context.reached === true;
    super(`The plane at ${planeUrl} did not answer. ${PlaneUnreachableError.next(planeUrl, origin, reached, context.reachedBefore === true)}`);
    this.name = "PlaneUnreachableError";
    this.planeUrl = planeUrl;
    this.origin = origin;
    this.reached = reached;
    this.cause = cause;
  }

  private static next(planeUrl: string, origin: string | null, reached: boolean, reachedBefore: boolean): string {
    if (reached) return "It answered a moment ago; try again in a moment, and ask your administrator if it stays silent.";
    const check = "Check the address and try again.";
    if (origin && !reachedBefore && origin !== originOf(planeUrl)) {
      return `${check} If the address is right, the plane may not allow pages served from ${origin}: an administrator adds ${origin} to TROUPE_CORS_ORIGINS on the plane.`;
    }
    return `${check} If the address is right, the plane may be down: ask your administrator.`;
  }
}

/**
 * Whether a failed sign-in is the provider not knowing the address it is sent back to: a
 * registration problem no retry fixes, which both apps explain instead of only printing.
 */
export function unregisteredRedirect(message: string): boolean {
  return /redirect_uri|AADSTS50011|invalid_client|unauthorized_client/i.test(message);
}

function originOf(url: string): string | null {
  try {
    return new URL(url).origin;
  } catch {
    return null;
  }
}

/** The origin a browser will put on its requests, or null outside a browser. */
export function currentOrigin(): string | null {
  const o = (globalThis as { location?: { origin?: string } }).location?.origin;
  return typeof o === "string" && o !== "null" ? o : null;
}

/**
 * One caller at a time per name, then the next.
 *
 * Web Locks where the host has them, because they hold across every tab on the origin:
 * a browser that has just restarted brings two tabs back at the same moment. A host
 * without them — an origin that is not a secure context — still gets one at a time
 * within the page, which is what StrictMode's second effect and a remount need.
 */
const queues = new Map<string, Promise<unknown>>();

function exclusively<T>(name: string, f: () => Promise<T>): Promise<T> {
  const locks = (globalThis as { navigator?: { locks?: LockManager } }).navigator?.locks;
  if (locks?.request) return locks.request(name, () => f()) as Promise<T>;
  const mine = (queues.get(name) ?? Promise.resolve()).then(() => f());
  const settled = mine.then(
    () => undefined,
    () => undefined,
  );
  queues.set(name, settled);
  void settled.then(() => {
    if (queues.get(name) === settled) queues.delete(name);
  });
  return mine;
}

/**
 * Whether the token endpoint refused the token, as opposed to failing to answer. OAuth
 * says no with a 400 (`invalid_grant`) or a 401 (`invalid_client`); a 5xx or a 429 is
 * the provider having a bad minute, and the token is still good once it has passed.
 */
function refused(e: unknown): e is PlaneHttpError {
  return e instanceof PlaneHttpError && (e.status === 400 || e.status === 401);
}

/** What a token endpoint said, in its own words: the status, `error` and `error_description`. */
function providerSaid(e: PlaneHttpError): string {
  try {
    const { error, error_description: description } = JSON.parse(e.body) as { error?: unknown; error_description?: unknown };
    if (typeof error === "string") return `HTTP ${e.status} ${error}${typeof description === "string" ? `: ${description}` : ""}`;
  } catch {
    /* not JSON; the body as it came */
  }
  return `HTTP ${e.status}${e.body ? `: ${e.body.slice(0, 200)}` : ""}`;
}


export interface AuthSessionOptions {
  planeUrl: string;
  store?: TokenStore;
  fetchImpl?: typeof fetch;
  /** Renew the plane token this many seconds before it expires. */
  renewMarginSeconds?: number;
  /**
   * The origin this client presents on its requests. Defaults to the browser's own,
   * and is worth passing when the caller supplies its own `fetchImpl` — the message a
   * blocked request turns into names this, and naming the wrong one is worse than
   * saying nothing.
   */
  origin?: string | null;
  /** Which planes this origin has reached before. Defaults to marks in `localStorage`. */
  reachedMarks?: ReachedMarks;
  /**
   * Force a sign-in flow instead of inferring one.
   *
   * The inference asks whether this looks like a browser, and a desktop webview looks
   * exactly like one — it has a `location` and Web Crypto — while having no redirect
   * worth coming back to: its origin is `tauri://localhost`, which no provider will
   * have registered. A host that knows what it is says so.
   */
  flow?: "redirect" | "device";
  /** For tests. */
  now?: () => number;
}

/**
 * One signed-in plane. Holds the discovery document, the refresh token (through the
 * store), and the current plane token; hands out a valid plane token on demand and
 * renews it when it is close to expiry.
 *
 * `restore()` is what a relaunch calls: it needs no interaction if the store still has
 * a refresh token the provider will honour.
 */
export class AuthSession {
  readonly plane: PlaneClient;
  readonly planeUrl: string;

  private readonly store: TokenStore;
  private readonly renewMargin: number;
  private readonly origin: string | null;
  private readonly now: () => number;
  private discovery: Discovery | null = null;
  private credential: PlaneCredential | null = null;
  private renewing: Promise<PlaneCredential> | null = null;
  private refusal: string | null = null;
  private unkept: string | null = null;
  private readonly forcedFlow: "redirect" | "device" | null;
  private readonly listeners = new Set<(credential: PlaneCredential) => void>();
  private breakglass = false;
  private readonly ended = new Set<(why: string) => void>();
  private readonly marks: ReachedMarks;
  private answered = false;

  constructor(opts: AuthSessionOptions) {
    this.planeUrl = trimEnd(opts.planeUrl, "/");
    this.plane = new PlaneClient(this.planeUrl, opts.fetchImpl ?? globalThis.fetch);
    this.store = opts.store ?? memoryTokenStore();
    this.renewMargin = opts.renewMarginSeconds ?? 120;
    this.origin = opts.origin === undefined ? currentOrigin() : opts.origin;
    this.marks = opts.reachedMarks ?? webReachedMarks();
    this.now = opts.now ?? (() => Date.now());
    this.forcedFlow = opts.flow ?? null;
  }

  /**
   * Sign in through the plane's break-glass door: `POST /auth/breakglass` with the
   * break-glass token, for a plane token that is the whole session. The plane answers 403
   * to a token it does not hold and 404 where no door is configured, and each is said in
   * a sentence; a `PlaneHttpError` with any other status is passed through. The plane's
   * `me` is asked once after the exchange, so `me` says what it says of the break-glass
   * subject, `breakglass: true` included.
   *
   * Nothing is persisted, so a `restore()` on this plane finds nothing: a reload asks for
   * the break-glass token again, which is the point of a door opened in an emergency.
   */
  static async breakGlass(planeUrl: string, breakglassToken: string, opts: Omit<AuthSessionOptions, "planeUrl" | "store" | "flow"> = {}): Promise<AuthSession> {
    const session = new AuthSession({ ...opts, planeUrl, store: memoryTokenStore() });
    let answer: BreakGlassAnswer;
    try {
      answer = await session.reachable(() => session.plane.breakGlass(breakglassToken));
    } catch (e) {
      if (e instanceof PlaneHttpError && e.status === 403) throw new Error("The plane refused this break-glass token.");
      if (e instanceof PlaneHttpError && e.status === 404) throw new Error(`This plane has no break-glass door: nothing at ${session.planeUrl}/auth/breakglass.`);
      throw e;
    }
    const expiresAt = typeof answer.expires_at === "number" ? answer.expires_at : Math.floor(Date.parse(answer.expires_at) / 1000);
    if (!Number.isFinite(expiresAt)) throw new Error(`the plane answered the break-glass exchange with no readable expiry: ${JSON.stringify(answer.expires_at)}`);
    const me = await session.reachable(() => session.plane.me(answer.token));
    session.breakglass = true;
    session.credential = {
      ...me,
      token: answer.token,
      expires_at: expiresAt,
      subject: answer.subject,
      teams: [],
      profiles: me.profiles ?? [],
      breakglass: true,
    };
    session.notify(session.credential);
    return session;
  }

  /**
   * One request to the plane. A `fetch` that fails before producing a response — a plane
   * down, an address mistyped, a cross-origin request refused — is reported as the plane
   * not answering, with what this session and this origin know of having reached it. An
   * HTTP error is the plane answering, so it is passed through untouched, and counts.
   */
  private async reachable<T>(f: () => Promise<T>): Promise<T> {
    try {
      const answer = await f();
      this.answeredNow();
      return answer;
    } catch (e) {
      if (e instanceof PlaneHttpError) {
        this.answeredNow();
        throw e;
      }
      if (e instanceof TypeError) {
        throw new PlaneUnreachableError(this.planeUrl, this.origin, e, { reached: this.answered, reachedBefore: this.marks.has(this.planeUrl) });
      }
      throw e;
    }
  }

  private answeredNow(): void {
    if (this.answered) return;
    this.answered = true;
    this.marks.mark(this.planeUrl);
  }

  /** Signed in through the break-glass door rather than the identity provider. */
  get isBreakGlass(): boolean {
    return this.breakglass;
  }

  /**
   * Hear when this session ends by itself, with the sentence `token()` throws from then
   * on. Today only the break-glass session does: its token expires and nothing renews it,
   * so a page that hears of it goes back to its sign-in rather than showing one failed
   * call after another. Returns the unsubscribe.
   */
  onEnded(listener: (why: string) => void): () => void {
    this.ended.add(listener);
    return () => void this.ended.delete(listener);
  }

  /** The key the refresh token is stored under; one per plane, so two are independent. */
  private get key(): string {
    return `refresh:${this.planeUrl}`;
  }

  get signedIn(): boolean {
    return this.credential !== null;
  }

  /** What the plane said about the person at the last exchange. */
  get me(): PlaneCredential | null {
    return this.credential;
  }

  /**
   * Hear of every plane token this session takes from now on, renewed or signed in with.
   * The daemon on this computer seals a private session with the token it was last handed
   * and cannot renew one itself, so it is handed each (issue #365). Returns the unsubscribe.
   */
  onCredential(listener: (credential: PlaneCredential) => void): () => void {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  }

  async discover(): Promise<Discovery> {
    if (!this.discovery) this.discovery = await this.reachable(() => this.plane.discover());
    return this.discovery;
  }

  /**
   * Which sign-in this host can do.
   *
   * A browser gets the redirect: the device grant needs the provider's device endpoint
   * to answer a cross-origin request, and Microsoft Entra does not — a page asking for
   * a code is refused before the request leaves, with no way to tell the page why.
   * Anything that is not a browser has no redirect to come back from and uses the
   * device grant, which is what it is for.
   */
  get preferredFlow(): "redirect" | "device" {
    if (this.forcedFlow) return this.forcedFlow;
    const hasLocation = typeof (globalThis as { location?: { href?: string } }).location?.href === "string";
    return hasLocation && Boolean(globalThis.crypto?.subtle) ? "redirect" : "device";
  }

  /**
   * Leave for the identity provider. Resolves with the URL to go to; the caller
   * navigates, so a desktop shell can open a system browser instead of this tab.
   */
  async beginRedirectSignIn(
    opts: Omit<BeginRedirectOptions, "discovery" | "planeUrl" | "redirectUri"> & { redirectUri?: string } = {},
  ): Promise<{ url: string; state: string }> {
    const discovery = await this.discover();
    const redirectUri = opts.redirectUri ?? (globalThis as { location?: { origin?: string } }).location?.origin;
    if (!redirectUri) throw new Error("no redirect URI, and no origin to infer one from");
    return beginRedirect({ ...opts, fetchImpl: opts.fetchImpl ?? this.plane.http, discovery, planeUrl: this.planeUrl, redirectUri });
  }

  /** Is the current URL a provider sending somebody back? Safe to call on every load. */
  static get returning(): boolean {
    return hasRedirectAnswer();
  }

  /**
   * Finish a redirect sign-in. Returns null when there is nothing to finish, so a page
   * can call it unconditionally. The code and state come off the address bar either
   * way — a failed sign-in that leaves them there would retry itself on every reload.
   */
  async completeRedirectSignIn(): Promise<PlaneCredential | null> {
    if (!hasRedirectAnswer()) return null;
    try {
      const answer = await completeRedirect(undefined, this.plane.http);
      if (!answer) return null;
      return await this.adopt(answer.tokens);
    } finally {
      scrubRedirect();
    }
  }

  /** Sign in with the device grant. Resolves once the person has approved. */
  async signIn(progress: SignInProgress = {}, signal?: AbortSignal): Promise<PlaneCredential> {
    const d = await this.discover();
    progress.onStatus?.("Asking the identity provider for a code…");
    const auth = await this.reachable(() => this.plane.startDeviceFlow(d));
    progress.onDeviceCode?.(auth);
    progress.onStatus?.("Waiting for you to approve the sign-in…");
    const tokens = await this.plane.pollDeviceFlow(d, auth, signal ? { signal } : {});
    return this.adopt(tokens);
  }

  /**
   * Sign in from what the store already holds. Returns null when there is nothing
   * stored or the provider has stopped honouring it — in which case the stored token
   * is thrown away, because a refresh token that has been refused will not recover.
   * A provider that fails to answer has refused nothing, so that throws and the token
   * stays for the next attempt.
   */
  async restore(): Promise<PlaneCredential | null> {
    const tokens = await this.refreshStored();
    return tokens ? this.enter(tokens) : null;
  }

  /**
   * Trade the stored refresh token for fresh tokens, and store the one it rotated to.
   *
   * One caller at a time per plane. The provider rotates the token on every use and
   * refuses the old one from then on, so two callers that read the same token — React's
   * StrictMode running the load effect twice, a remount, two tabs coming back at once —
   * would have one of them refused, and the refused one would clear the store, taking
   * the token the other had just been given with it: a reload that signs the person out.
   * Inside the lock the token is read afresh, so whoever goes second spends the one the
   * first was given. A store shared with other programs brings a lock of its own, held
   * inside this one, so the terminal client refreshing the same token waits its turn too.
   */
  private refreshStored(): Promise<IdpTokens | null> {
    const store = this.store;
    return exclusively(`troupe.auth.${this.key}`, () =>
      store.lock ? store.lock(this.key, () => this.refreshHeld()) : this.refreshHeld(),
    );
  }

  private async refreshHeld(): Promise<IdpTokens | null> {
    const refresh = await this.store.read(this.key);
    if (!refresh) return null;
    const d = await this.discover();
    let tokens: IdpTokens;
    try {
      tokens = await this.reachable(() => this.plane.refreshIdp(d, refresh));
    } catch (e) {
      if (!refused(e)) throw e; // the plane, the network, or a provider that did not answer
      // Said out loud, because the only other trace is the sign-in screen, and that
      // looks the same whatever the provider's reason was.
      this.refusal = providerSaid(e);
      console.warn(`troupe: the identity provider refused the stored sign-in for ${this.planeUrl}, so it has been forgotten (${this.refusal})`);
      // Only the token that was refused: anything else in the store now was put there
      // since, by a sign-in or a tab that does not share this lock.
      if ((await this.store.read(this.key)) === refresh) await this.store.clear(this.key);
      return null;
    }
    this.refusal = null;
    if (tokens.refresh_token) await this.keep(tokens.refresh_token);
    return tokens;
  }

  /** Forget the refresh token and the plane token. The provider's session is its own. */
  async signOut(): Promise<void> {
    this.credential = null;
    await this.store.clear(this.key);
  }

  /**
   * A plane token good for at least the renewal margin, renewed from the stored refresh
   * token if the one in hand is close to running out. Concurrent callers share one
   * renewal rather than racing the provider's rotation.
   *
   * A break-glass session has no refresh token and no margin: its token is answered up
   * to its expiry, and from then on this throws, once telling whoever listens with
   * `onEnded` that the session is over.
   */
  async token(): Promise<string> {
    const c = this.credential;
    if (this.breakglass) {
      if (c && c.expires_at * 1000 > this.now()) return c.token;
      const why = c
        ? `The break-glass session ended at ${new Date(c.expires_at * 1000).toISOString()}: nothing renews it. Sign in again.`
        : "The break-glass session has been signed out. Sign in again.";
      if (c) {
        this.credential = null;
        for (const listener of this.ended) {
          try {
            listener(why);
          } catch {
            // A listener's failure is its own; the session is over either way.
          }
        }
      }
      throw new Error(why);
    }
    if (c && c.expires_at * 1000 - this.now() > this.renewMargin * 1000) return c.token;
    if (this.renewing) return (await this.renewing).token;
    this.renewing = this.renew().finally(() => {
      this.renewing = null;
    });
    return (await this.renewing).token;
  }

  private async renew(): Promise<PlaneCredential> {
    const restored = await this.restore();
    if (restored) return restored;
    const why = this.refusal ? ` (${this.refusal})` : "";
    throw new Error(`signed out: the identity provider would not renew this session${why}`);
  }

  /** A sign-in's tokens: persist the refresh token, then exchange for a plane token. */
  private async adopt(tokens: IdpTokens): Promise<PlaneCredential> {
    if (!(tokens.id_token ?? tokens.access_token)) throw new Error("the identity provider returned no id token");
    // Persisted before the exchange: a rotated refresh token that is dropped because
    // the exchange failed would lock the person out until they signed in again.
    if (tokens.refresh_token) {
      await this.keep(tokens.refresh_token);
    } else {
      // A sign-in that ends at the next reload, and nothing else would say so. Entra
      // and Authentik issue a refresh token only for `offline_access`, and Authentik
      // only when the provider's own scope list carries it as well.
      console.warn(`troupe: the identity provider issued no refresh token for ${this.planeUrl}, so a reload will ask for a sign-in again. Its scopes need "offline_access", allowed for this client.`);
    }
    return this.enter(tokens);
  }

  /**
   * Store the refresh token the provider just gave. A store that refuses it does not undo
   * a sign-in the provider has already answered, and the token it rotated from is spent:
   * the session goes on with what it holds, and `notKept` says, in a sentence, that the
   * next launch will ask for a sign-in again.
   */
  private async keep(refresh: string): Promise<void> {
    try {
      await this.store.write(this.key, refresh);
      this.unkept = null;
    } catch (e) {
      this.unkept = `This sign-in could not be kept in the credential store, so the next launch will ask you to sign in again: ${errorText(e)}`;
      console.warn(`troupe: ${this.unkept}`);
    }
  }

  /** Why the last sign-in or renewal was not stored, in a sentence; null when it was. */
  get notKept(): string | null {
    return this.unkept;
  }

  /** Exchange the provider's id token for a plane token. */
  private async enter(tokens: IdpTokens): Promise<PlaneCredential> {
    const idToken = tokens.id_token ?? tokens.access_token;
    if (!idToken) throw new Error("the identity provider returned no id token");
    const credential = await this.reachable(() => this.plane.exchange(idToken));
    this.credential = credential;
    this.notify(credential);
    return credential;
  }

  private notify(credential: PlaneCredential): void {
    for (const listener of this.listeners) {
      try {
        listener(credential);
      } catch {
        // A listener's failure is its own; the token is taken either way.
      }
    }
  }

  /**
   * One authenticated plane call made by a `PlaneClient` method, with the token renewed first
   * if it is due: `auth.withToken((plane, token) => plane.reviewSession(token, id))`. A view
   * asks the plane this way, so every call has its typed wrapper and its unreachable sentence.
   */
  async withToken<T>(call: (plane: PlaneClient, token: string) => Promise<T>): Promise<T> {
    const token = await this.token();
    return this.reachable(() => call(this.plane, token));
  }

  /** One authenticated plane call by method name, for a client of its own (`AdminApi`, `PlaneOwn`) that types its methods. */
  rpc<T = unknown>(method: string, params: unknown = {}): Promise<T> {
    return this.withToken((plane, token) => plane.rpc<T>(token, method, params));
  }
}
