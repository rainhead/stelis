# syntax=docker/dockerfile:1
#
# The Stelis image (ADR 0017, st-9ov): Racket, the engine's packages and the engine
# itself, compiled, in one image built once per commit by the image workflow
# (.github/workflows/image.yml) and published as ghcr.io/rainhead/stelis:<commit>.
#
# A project that builds with Stelis takes the two trees out of it by digest instead
# of installing Racket and fetching the engine in its own Dockerfile:
#
#   ARG STELIS_IMAGE=ghcr.io/rainhead/stelis@sha256:...   # scripts/image-digest.sh <commit>
#   FROM ${STELIS_IMAGE} AS stelis
#   ...
#   COPY --from=stelis /opt/racket /opt/racket
#   COPY --from=stelis /opt/stelis /opt/stelis
#   ENV PATH=/opt/racket/bin:$PATH
#
# Both trees must land at the same paths: a unix-style Racket install records its
# prefix, and the engine's compiled bytecode records where its sources are. The
# host image must carry libcrypto (libssl3t64 on Debian 13, libssl3 on 12; see the
# final stage below).
#
# Build it by hand (the workflow passes the same arguments):
#
#   docker build --build-arg STELIS_COMMIT="$(git rev-parse HEAD)" -t stelis .
#   docker run --rm stelis --help
#
# What the build downloads: the pinned Racket build (racket-downloads.tsv, through
# STELIS_DOWNLOAD_MIRROR first when that build arg is given) and the packages from
# the sources racket-deps.txt pins, both through scripts/install-racket.sh, so the
# image installs exactly what a host running that script would. The packages are
# fetched here once, which is why they need no mirror of their own.

# Pinned by digest, the way the actions in .github/workflows are pinned by commit:
# the index digest of debian:trixie-slim on 2026-12-13. Debian 13. The two trees
# depend on nothing the base compiled (Racket is upstream's prebuilt build, the
# engine is Chez machine code), so a consumer on Debian 12 can still copy them.
# To move it: `docker buildx imagetools inspect debian:trixie-slim` and replace the
# digest and the date.
ARG DEBIAN_IMAGE=debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# --- install Racket and compile the engine -----------------------------------
FROM ${DEBIAN_IMAGE} AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

# The install step reads only the six files it pins, so its layer is cached
# across engine commits that leave them alone: a change to src/ does not fetch
# Racket again.
ARG STELIS_DOWNLOAD_MIRROR
COPY scripts/install-racket.sh scripts/native-code.rkt scripts/preflight.sh /opt/stelis/scripts/
COPY racket-version racket-deps.txt racket-downloads.tsv /opt/stelis/
RUN STELIS_DOWNLOAD_MIRROR="$STELIS_DOWNLOAD_MIRROR" \
      bash /opt/stelis/scripts/install-racket.sh --prefix /opt/racket
ENV PATH=/opt/racket/bin:$PATH

# The engine: the whole checkout (.dockerignore keeps out .git, the beads database
# and local state), compiled, with the commit it came from written beside it so a
# consumer's build can assert that the digest it pinned is the commit it meant.
# Every library module is compiled, not only what main.rkt requires: a project's
# graph lives in its own repository (ADR 0020) and requires engine modules main.rkt
# never does (beeatlas's taxon-inherit, corrections-drift, duckdb). A consumer's image
# compiles its graph as an unprivileged user that cannot write /opt/stelis, so an
# engine module left uncompiled here would fail that build, or recompile in memory
# on every start.
ARG STELIS_COMMIT
COPY . /opt/stelis/
RUN test -n "$STELIS_COMMIT" \
 && echo "$STELIS_COMMIT" > /opt/stelis/commit \
 && cd /opt/stelis/src \
 && raco make main.rkt $(ls *.rkt | grep -v -e '-test[.]rkt$' -e '^info[.]rkt$') \
 && cd / \
 && bash /opt/stelis/scripts/link-collection.sh \
 && bash /opt/stelis/scripts/preflight.sh \
 && racket /opt/stelis/src/main.rkt --help > /dev/null

# --- the image: the two trees on a bare base ---------------------------------
# A consumer of this image is the stage below: it copies the two trees and sets
# PATH. Nothing the install needed (curl, the CA store) comes along. What does
# come from the base is the shared libraries the trees load: glibc and zlib,
# which Racket links, and libcrypto, which the sha package opens through the FFI
# (its SHA-1 is what addresses every 'file artifact). On Debian 13 that is
# libssl3t64 (Debian 12 called it libssl3, which 13 keeps only as a virtual name);
# the build stage had it only as a dependency of the CA store, and so does a
# consumer that installs curl, which is why no preflight saw it missing until
# the suite ran in this stage.
FROM ${DEBIAN_IMAGE}
RUN apt-get update \
 && apt-get install -y --no-install-recommends libssl3t64 \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /opt/racket /opt/racket
COPY --from=build /opt/stelis /opt/stelis
ENV PATH=/opt/racket/bin:$PATH
ARG STELIS_COMMIT
LABEL org.opencontainers.image.source=https://github.com/rainhead/stelis \
      org.opencontainers.image.revision=$STELIS_COMMIT \
      org.opencontainers.image.title=stelis \
      org.opencontainers.image.description="Stelis: Racket, its packages and the compiled engine, at one commit"
ENTRYPOINT ["racket", "/opt/stelis/src/main.rkt"]
CMD ["--help"]
