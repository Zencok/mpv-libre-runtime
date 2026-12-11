#!/usr/bin/env bash
# Verify a packaged Unix runtime: AC-4 decode and HTTPS in ffmpeg and libmpv.
set -euo pipefail

RUNTIME_DIRECTORY=${1:?Runtime directory is required}
FIXTURE_PATH=${2:?Fixture path is required}
RUNTIME_DIRECTORY=$(cd "${RUNTIME_DIRECTORY}" && pwd)
FIXTURE_PATH=$(cd "$(dirname "${FIXTURE_PATH}")" && pwd)/$(basename "${FIXTURE_PATH}")

log() {
    printf 'verify: %s\n' "$*"
}

fail() {
    printf 'verify failed: %s\n' "$*" >&2
    exit 1
}

test -s "${RUNTIME_DIRECTORY}/ffmpeg" || fail "ffmpeg missing"
test -s "${RUNTIME_DIRECTORY}/ffprobe" || fail "ffprobe missing"
test -s "${RUNTIME_DIRECTORY}/runtime.json" || fail "runtime.json missing"
test -s "${RUNTIME_DIRECTORY}/NOTICE.md" || fail "NOTICE.md missing"
test -s "${RUNTIME_DIRECTORY}/licenses/librempeg/COPYING.AGPLv3" || fail "AGPL license missing"
test -s "${RUNTIME_DIRECTORY}/licenses/mpv/LICENSE.GPL" || fail "mpv GPL license missing"
test -s "${RUNTIME_DIRECTORY}/licenses/mpv/LICENSE.LGPL" || fail "mpv LGPL license missing"

if [ "$(uname -s)" = "Darwin" ]; then
    LIBRARY_PATH="${RUNTIME_DIRECTORY}/lib/libmpv.2.dylib"
    DL_FLAG=""
    export DYLD_LIBRARY_PATH="${RUNTIME_DIRECTORY}/lib${DYLD_LIBRARY_PATH:+:${DYLD_LIBRARY_PATH}}"
else
    LIBRARY_PATH="${RUNTIME_DIRECTORY}/lib/libmpv.so.2"
    DL_FLAG="-ldl"
    export LD_LIBRARY_PATH="${RUNTIME_DIRECTORY}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    test -e "${RUNTIME_DIRECTORY}/lib/libstdc++.so.6" || fail "libstdc++.so.6 was not packaged"
    test -e "${RUNTIME_DIRECTORY}/lib/libgcc_s.so.1" || fail "libgcc_s.so.1 was not packaged"
fi
test -s "${LIBRARY_PATH}" || fail "libmpv missing at ${LIBRARY_PATH}"

for forbidden in include libmpv.a libmpv.dll.a; do
    if [ -e "${RUNTIME_DIRECTORY}/${forbidden}" ]; then
        fail "runtime contains forbidden SDK entry: ${forbidden}"
    fi
done

if [ "$(uname -s)" = "Darwin" ]; then
    log "verifying code signatures"
    # A stale code signature kills Electron utility children (CS_KILL) even
    # though plain dlopen probes tolerate it, so gate on codesign here.
    for binary in "${RUNTIME_DIRECTORY}/ffmpeg" \
                  "${RUNTIME_DIRECTORY}/ffprobe" \
                  "${RUNTIME_DIRECTORY}"/lib/*.dylib; do
        [ -e "${binary}" ] || fail "expected runtime binary is missing: ${binary}"
        codesign --verify --strict "${binary}" \
            || fail "invalid or missing code signature: ${binary}"
    done
fi

log "checking LibreMPEG AC-4 decoder list"
"${RUNTIME_DIRECTORY}/ffmpeg" -hide_banner -decoders 2>&1 \
    | grep -E '[[:space:]]ac4[[:space:]]' >/dev/null \
    || fail "AC-4 decoder missing from ffmpeg -decoders"

log "decoding AC-4 fixture"
"${RUNTIME_DIRECTORY}/ffmpeg" -hide_banner -v error \
    -i "${FIXTURE_PATH}" -t 2 -f null - \
    || fail "ffmpeg failed to decode AC-4 fixture"

log "checking HTTPS and TLS input protocols"
PROTOCOLS=$("${RUNTIME_DIRECTORY}/ffmpeg" -hide_banner -protocols 2>&1) \
    || fail "ffmpeg failed to list protocols"
for protocol in https tls; do
    printf '%s\n' "${PROTOCOLS}" | awk '/^Input:/{input=1;next} /^Output:/{input=0} input{print $1}' \
        | grep -Fx "${protocol}" >/dev/null \
        || fail "${protocol} input protocol missing from ffmpeg"
done

log "probing libmpv client API"
PROBE_ROOT=$(mktemp -d)
HTTPS_PID=""
cleanup() {
    if [ -n "${HTTPS_PID}" ]; then
        kill "${HTTPS_PID}" 2>/dev/null || true
        wait "${HTTPS_PID}" 2>/dev/null || true
    fi
    rm -rf "${PROBE_ROOT}"
}
trap cleanup EXIT

# Exercise TLS with an isolated test CA, including rejection of an unrelated CA.
cat > "${PROBE_ROOT}/server.cnf" <<'EOF'
[req]
prompt = no
distinguished_name = dn
[dn]
CN = localhost
[server]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,IP:127.0.0.1
EOF
cat > "${PROBE_ROOT}/ca.cnf" <<'EOF'
[req]
prompt = no
distinguished_name = dn
x509_extensions = ca
[dn]
CN = Runtime smoke test CA
[ca]
basicConstraints = critical,CA:true
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF
{
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
        -config "${PROBE_ROOT}/ca.cnf" \
        -keyout "${PROBE_ROOT}/ca-key.pem" -out "${PROBE_ROOT}/ca.pem" &&
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 1 \
        -config "${PROBE_ROOT}/ca.cnf" -subj '/CN=Unrelated smoke test CA' \
        -keyout "${PROBE_ROOT}/wrong-ca-key.pem" -out "${PROBE_ROOT}/wrong-ca.pem" &&
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -config "${PROBE_ROOT}/server.cnf" \
        -keyout "${PROBE_ROOT}/key.pem" -out "${PROBE_ROOT}/server.csr" &&
    openssl x509 -req -sha256 -days 1 -in "${PROBE_ROOT}/server.csr" \
        -CA "${PROBE_ROOT}/ca.pem" -CAkey "${PROBE_ROOT}/ca-key.pem" -CAcreateserial \
        -extfile "${PROBE_ROOT}/server.cnf" -extensions server -out "${PROBE_ROOT}/cert.pem"
} >"${PROBE_ROOT}/openssl.log" 2>&1 || fail "could not create HTTPS fixture certificates"
python3 - "${PROBE_ROOT}" "${FIXTURE_PATH}" <<'PY' &
import http.server
import pathlib
import re
import ssl
import sys

root, fixture = map(pathlib.Path, sys.argv[1:])

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/fixture.mp4":
            self.send_error(404)
            return
        size = fixture.stat().st_size
        start, end = 0, size - 1
        requested = self.headers.get("Range")
        if requested:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", requested)
            if not match:
                self.send_error(416)
                return
            start = int(match[1])
            end = min(int(match[2]), end) if match[2] else end
            if start > end:
                self.send_error(416)
                return
        self.send_response(206 if requested else 200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        if requested:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        try:
            with fixture.open("rb") as source:
                source.seek(start)
                remaining = end - start + 1
                while remaining:
                    chunk = source.read(min(65536, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(root / "cert.pem", root / "key.pem")
server.socket = context.wrap_socket(server.socket, server_side=True)
(root / "port").write_text(str(server.server_port), encoding="ascii")
server.serve_forever()
PY
HTTPS_PID=$!
for attempt in {1..100}; do
    [ ! -s "${PROBE_ROOT}/port" ] || break
    kill -0 "${HTTPS_PID}" 2>/dev/null || fail "HTTPS fixture server exited"
    sleep 0.1
done
test -s "${PROBE_ROOT}/port" || fail "HTTPS fixture server did not start"
HTTPS_URL="https://127.0.0.1:$(cat "${PROBE_ROOT}/port")/fixture.mp4"
log "decoding AC-4 over HTTPS with packaged ffmpeg"
"${RUNTIME_DIRECTORY}/ffmpeg" -hide_banner -v error -nostdin \
    -rw_timeout 15000000 -tls_verify 1 -ca_file "${PROBE_ROOT}/ca.pem" \
    -i "${HTTPS_URL}" -t 2 -f null - \
    || fail "ffmpeg failed to decode HTTPS fixture"
if "${RUNTIME_DIRECTORY}/ffmpeg" -hide_banner -v error -nostdin \
    -rw_timeout 15000000 -tls_verify 1 -ca_file "${PROBE_ROOT}/wrong-ca.pem" \
    -i "${HTTPS_URL}" -t 2 -f null - >"${PROBE_ROOT}/untrusted-ffmpeg.log" 2>&1; then
    fail "ffmpeg accepted an untrusted HTTPS fixture certificate"
fi

cat > "${PROBE_ROOT}/probe.c" <<'EOF'
#include <dlfcn.h>
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Stable public libmpv event ABI; no SDK is shipped in the runtime. */
typedef struct {
    int event_id;
    int error;
    uint64_t reply_userdata;
    void *data;
} event;

typedef void *(*create_fn)(void);
typedef int (*set_option_fn)(void *, const char *, const char *);
typedef int (*initialize_fn)(void *);
typedef char *(*get_property_fn)(void *, const char *);
typedef unsigned long (*api_version_fn)(void);
typedef void (*free_fn)(void *);
typedef void (*destroy_fn)(void *);
typedef int (*command_fn)(void *, const char **);
typedef event *(*wait_event_fn)(void *, double);

static void *symbol(void *library, const char *name) {
    void *value = dlsym(library, name);
    if (!value) {
        fprintf(stderr, "Missing symbol %s: %s\n", name, dlerror());
        exit(2);
    }
    return value;
}

/* MPV_FORMAT_STRING renders protocol-list as comma-separated protocol names. */
static int has_protocol(const char *list, const char *name) {
    if (!list) return 0;
    size_t length = strlen(name);
    while (*list) {
        const char *comma = strchr(list, ',');
        const char *end = comma ? comma : list + strlen(list);
        while (list < end && isspace((unsigned char)*list)) list++;
        while (end > list && isspace((unsigned char)end[-1])) end--;
        if ((size_t)(end - list) == length && !memcmp(list, name, length)) return 1;
        if (!comma) break;
        list = comma + 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!library) {
        fprintf(stderr, "dlopen failed: %s\n", dlerror());
        return 2;
    }
    create_fn create = (create_fn)symbol(library, "mpv_create");
    set_option_fn set_option = (set_option_fn)symbol(library, "mpv_set_option_string");
    initialize_fn initialize = (initialize_fn)symbol(library, "mpv_initialize");
    get_property_fn get_property = (get_property_fn)symbol(library, "mpv_get_property_string");
    api_version_fn api_version = (api_version_fn)symbol(library, "mpv_client_api_version");
    free_fn mpv_free = (free_fn)symbol(library, "mpv_free");
    destroy_fn destroy = (destroy_fn)symbol(library, "mpv_terminate_destroy");
    command_fn command = (command_fn)symbol(library, "mpv_command");
    wait_event_fn wait_event = (wait_event_fn)symbol(library, "mpv_wait_event");
    void *player = create();
    if (!player) {
        fprintf(stderr, "mpv_create returned NULL\n");
        return 3;
    }
    const char *options[][2] = {
        {"config", "no"}, {"ao", "null"}, {"vo", "null"},
        {"pause", "yes"}, {"tls-verify", "yes"}, {"tls-ca-file", argv[3]},
        {"network-timeout", "15"},
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++) {
        if (set_option(player, options[i][0], options[i][1]) < 0) {
            fprintf(stderr, "Cannot set probe option %s\n", options[i][0]);
            destroy(player);
            return 4;
        }
    }
    if (initialize(player) < 0) {
        fprintf(stderr, "mpv_initialize failed\n");
        destroy(player);
        return 4;
    }
    char *decoders = get_property(player, "decoder-list");
    if (!decoders || !strstr(decoders, "\"codec\":\"ac4\"")) {
        fprintf(stderr, "libmpv decoder-list does not contain AC-4\n");
        if (decoders) mpv_free(decoders);
        destroy(player);
        return 5;
    }
    mpv_free(decoders);
    char *protocols = get_property(player, "protocol-list");
    if (!has_protocol(protocols, "https") || !has_protocol(protocols, "tls")) {
        fprintf(stderr, "libmpv protocol-list must contain HTTPS and TLS\n");
        if (protocols) mpv_free(protocols);
        destroy(player);
        return 6;
    }
    mpv_free(protocols);
    const char *load[] = {"loadfile", argv[2], NULL};
    if (command(player, load) < 0) {
        fprintf(stderr, "libmpv HTTPS loadfile failed\n");
        destroy(player);
        return 7;
    }
    int loaded = 0;
    time_t deadline = time(NULL) + 30;
    while (time(NULL) < deadline) {
        event *result = wait_event(player, 0.25);
        if (result->event_id == 8) { /* MPV_EVENT_FILE_LOADED */
            loaded = 1;
            break;
        }
        if (result->event_id == 7 || result->event_id == 1) break; /* END_FILE / SHUTDOWN */
    }
    if (!loaded) {
        fprintf(stderr, "libmpv did not load the HTTPS fixture\n");
        destroy(player);
        return 8;
    }
    unsigned long version = api_version();
    printf("libmpv client API %lu.%lu; LibreMPEG AC-4 and HTTPS load verified.\n",
        (version >> 16) & 0xffff, version & 0xffff);
    destroy(player);
    dlclose(library);
    return 0;
}
EOF

cc -O2 -o "${PROBE_ROOT}/probe" "${PROBE_ROOT}/probe.c" ${DL_FLAG}
if ! "${PROBE_ROOT}/probe" "${LIBRARY_PATH}" "${HTTPS_URL}" "${PROBE_ROOT}/ca.pem"; then
    if [ "$(uname -s)" != "Darwin" ]; then
        log "ldd for packaged libmpv:"
        ldd "${LIBRARY_PATH}" || true
    else
        log "otool -L for packaged libmpv:"
        otool -L "${LIBRARY_PATH}" || true
    fi
    fail "libmpv probe failed"
fi
if "${PROBE_ROOT}/probe" "${LIBRARY_PATH}" "${HTTPS_URL}" "${PROBE_ROOT}/wrong-ca.pem" \
    >"${PROBE_ROOT}/untrusted-mpv.log" 2>&1; then
    fail "libmpv accepted an untrusted HTTPS fixture certificate"
fi

log "ok"
