# Multi-stage build: compile the Odin server + preprocess tool, bake the model
# into the image, then ship a thin runtime. Built and run on ubuntu:24.04 to
# match the contest grading machine (Ubuntu 24.04). Targets Haswell so the
# binary runs on the Mac Mini Late 2014.

FROM ubuntu:24.04 AS build

ARG ODIN_VERSION=dev-2026-05
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl clang \
 && rm -rf /var/lib/apt/lists/*

# The Odin release is statically linked (LLVM bundled); we only need a linker.
RUN curl -sSL -o /tmp/odin.tar.gz \
      "https://github.com/odin-lang/Odin/releases/download/${ODIN_VERSION}/odin-linux-amd64-${ODIN_VERSION}.tar.gz" \
 && mkdir -p /opt/odin \
 && tar xzf /tmp/odin.tar.gz -C /opt/odin --strip-components=1 \
 && rm /tmp/odin.tar.gz
ENV PATH="/opt/odin:${PATH}"

WORKDIR /src
COPY src ./src
COPY cmd ./cmd
COPY tools ./tools

ARG ODINFLAGS="-o:speed -no-bounds-check -disable-assert -microarch:haswell"
RUN odin build cmd/server     -out:/otto-server ${ODINFLAGS} \
 && odin build tools/preprocess -out:/preprocess  ${ODINFLAGS}

# Bake the model from the reference dataset (provided in the build context).
COPY resources/references.json.gz /tmp/references.json.gz
RUN gzip -dc /tmp/references.json.gz > /tmp/references.json \
 && /preprocess /tmp/references.json /model.bin \
 && rm -f /tmp/references.json /tmp/references.json.gz

FROM ubuntu:24.04 AS runtime
COPY --from=build /otto-server /usr/local/bin/otto-server
COPY --from=build /model.bin /model.bin
ENV OTTO_MODEL=/model.bin \
    OTTO_PORT=8080
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/otto-server"]
