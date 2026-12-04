# The GUI as one static bundle behind nginx.
#
# There is no server here, and that is the point: the GUI is a protocol client, so what
# ships is HTML, CSS and JavaScript, and every call it makes goes to the plane or to a
# worker from the browser. Nothing in this image holds a secret, talks to a database, or
# needs to be told anything at runtime except where it is mounted.
#
#   docker build --build-context licences=../.. --build-arg TROUPE_GUI_BASE=app -t troupe-gui .
#
# The value is written without slashes on purpose: a POSIX shell on Windows rewrites a
# leading `/` into a drive path on its way to `--build-arg`, and the result is a bundle
# whose asset URLs begin `/Program Files/Git/app/` — an image that builds perfectly and
# serves nothing. `app`, `/app` and `/app/` are all accepted and mean the same thing.
#
# `TROUPE_GUI_BASE` is baked in at build time because Vite rewrites every asset URL with
# it. An image built for `/app/` is not the same image as one built for `/`, and pretending
# otherwise with a runtime substitution over minified output is the kind of cleverness
# that fails on the one asset the regex missed.
#
# `--build-context licences=<the repository's root>` is the one thing read from outside
# this directory: LICENSE, NOTICE and THIRD-PARTY-NOTICES.txt, which go into the image
# because Apache-2.0 and the licences of the packages in the bundle ask that they go with
# every copy; PROTOCOL.md, whose error table the client's tests hold the client's own
# to (`packages/client/test/errors.test.ts`); and the per-tool rule cases
# (`apps/troupe_protocol/test/support/permission_rules.json`), which
# `packages/client/test/rules.test.ts` reads. Only those five are sent: the repository's
# `.dockerignore` decides, and a file this image reads from there is re-included in it by
# name. Without it the
# stages below stop at the first COPY that reads it: `lstat /PROTOCOL.md: no such file or
# directory`.

FROM scratch AS licences

FROM node:24-bookworm-slim AS build

# Corepack pins pnpm to whatever `packageManager` in package.json says, so the build uses
# the same version a developer does rather than whatever is newest today.
RUN corepack enable

WORKDIR /src

# Manifests first: the dependency layer is then cached until a manifest actually changes,
# which is the difference between a ten second rebuild and a two minute one.
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
COPY packages/client/package.json packages/client/
COPY packages/bench/package.json packages/bench/
COPY packages/test-support/package.json packages/test-support/
COPY apps/desktop/package.json apps/desktop/
COPY apps/console/package.json apps/console/
COPY apps/editor/package.json apps/editor/
RUN pnpm install --frozen-lockfile

COPY . .
# Where that test looks for it from `packages/client/test`: the repository's root, which
# is `/` here.
COPY --from=licences PROTOCOL.md /PROTOCOL.md
# And the per-tool rule cases the protocol's own test reads, which `test/rules.test.ts`
# holds the client's reading of a rule to, from the same root.
COPY --from=licences apps/troupe_protocol/test/support/permission_rules.json /apps/troupe_protocol/test/support/permission_rules.json

ARG TROUPE_GUI_BASE=/
ENV TROUPE_GUI_BASE=${TROUPE_GUI_BASE}

# The administrative console (apps/console) is an app of its own, built into the same
# image beside the desktop app's web build and served from `/console/` in it, so a
# deployment that serves one serves the other with nothing more to build, pull or run.
# Where the chart mounts it is baked in the same way, and for the same reason; the chart's
# `console.basePath` must match it. Written without slashes, as `TROUPE_GUI_BASE` is.
ARG TROUPE_CONSOLE_BASE=console
ENV TROUPE_CONSOLE_BASE=${TROUPE_CONSOLE_BASE}

# Typecheck and test on the way through. An image that builds from code that does not
# typecheck is an image nobody can reason about, and the suite is eight seconds.
RUN pnpm --filter @troupe/client build \
 && pnpm --filter @troupe/client test \
 && pnpm --filter @troupe/desktop build \
 && pnpm --filter @troupe/console build


FROM nginxinc/nginx-unprivileged:1.29-alpine AS runtime

# Unprivileged: the image runs as uid 101 and listens on 8080, so the Pod needs no
# capability to bind a port and no root in the container.
COPY --from=build /src/apps/desktop/dist /usr/share/nginx/html
COPY --from=build /src/apps/console/dist /usr/share/nginx/html/console
COPY docker/nginx.conf /etc/nginx/conf.d/default.conf
# Outside `conf.d`, which nginx reads whole at the `http` level: this is included by the
# server and its locations, where the headers belong (Decision 803).
COPY docker/headers.conf /etc/nginx/troupe/headers.conf
COPY --from=licences LICENSE NOTICE THIRD-PARTY-NOTICES.txt /usr/share/doc/troupe/

EXPOSE 8080

# A container that cannot serve its own index is not ready, and saying so is one line.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s \
  CMD ["/bin/sh", "-c", "wget -q -O /dev/null http://127.0.0.1:8080/healthz || exit 1"]
