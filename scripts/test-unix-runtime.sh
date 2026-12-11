#!/usr/bin/env bash
# Regression harness for build configuration and packaged verifier failure gates.
# Fake media binaries exercise verifier control flow, not codec/TLS implementation.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "${TEST_ROOT}"' EXIT
mkdir -p "${TEST_ROOT}/bin"
cat > "${TEST_ROOT}/bin/git" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "${TEST_ROOT}/bin/make" <<'EOF'
#!/usr/bin/env bash
exit 77
EOF
chmod +x "${TEST_ROOT}/bin/"*

for target in darwin-arm64 darwin-x64 linux-arm64 linux-x64; do
    source_root="${TEST_ROOT}/.build/${target}/sources/librempeg"
    mkdir -p "${source_root}"
    cat > "${source_root}/configure" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > configure-args
EOF
    chmod +x "${source_root}/configure"
    status=0
    (cd "${TEST_ROOT}" && PATH="${TEST_ROOT}/bin:${PATH}" \
        RUNTIME_TARGET="${target}" RUNTIME_ARTIFACT=test.tar.xz \
        MPV_REPOSITORY=test MPV_COMMIT=test LIBREMPEG_REPOSITORY=test \
        LIBREMPEG_COMMIT=test LIBPLACEBO_REPOSITORY=test LIBPLACEBO_COMMIT=test \
        bash "${ROOT}/build/unix/build.sh") >"${TEST_ROOT}/build.log" 2>&1 || status=$?
    [ "${status}" -eq 77 ] || { cat "${TEST_ROOT}/build.log"; exit 1; }
    grep -Fx -- '--disable-autodetect' "${source_root}/configure-args"
    if [[ "${target}" == darwin-* ]]; then
        expected=--enable-securetransport
        forbidden=--enable-gnutls
    else
        expected=--enable-gnutls
        forbidden=--enable-securetransport
    fi
    grep -Fx -- "${expected}" "${source_root}/configure-args"
    if grep -Fx -- "${forbidden}" "${source_root}/configure-args"; then
        echo "Unexpected TLS backend for ${target}" >&2
        exit 1
    fi
done

# The rest uses the host's shared-library ABI and C compiler.
if [ "$(uname -s)" != Linux ]; then
    echo "Build configuration passed; verifier harness requires Linux."
    exit 0
fi
runtime="${TEST_ROOT}/runtime"
mkdir -p "${runtime}/lib" "${runtime}/licenses/librempeg" "${runtime}/licenses/mpv"
for entry in ffprobe runtime.json NOTICE.md licenses/librempeg/COPYING.AGPLv3 \
    licenses/mpv/LICENSE.GPL licenses/mpv/LICENSE.LGPL; do
    printf 'test\n' > "${runtime}/${entry}"
done
ln -s "$(cc -print-file-name=libstdc++.so.6)" "${runtime}/lib/libstdc++.so.6"
ln -s "$(cc -print-file-name=libgcc_s.so.1)" "${runtime}/lib/libgcc_s.so.1"
printf 'loopback fixture bytes\n' > "${TEST_ROOT}/fixture.mp4"
cat > "${runtime}/ffmpeg" <<'PY'
#!/usr/bin/env python3
import os
import ssl
import sys
import urllib.request

scenario = os.environ.get("SCENARIO", "success")
if "-decoders" in sys.argv:
    print(" A....D ac4 test decoder")
elif "-protocols" in sys.argv:
    print("Input:")
    if scenario not in ("no_https", "output_only"):
        print("https")
    if scenario != "no_tls":
        print("tls")
    print("Output:\nhttps\ntls")
elif "-i" in sys.argv:
    url = sys.argv[sys.argv.index("-i") + 1]
    if url.startswith("https://"):
        assert sys.argv[sys.argv.index("-tls_verify") + 1] == "1"
        ca = sys.argv[sys.argv.index("-ca_file") + 1]
        if scenario == "accept_untrusted_ffmpeg" and ca.endswith("wrong-ca.pem"):
            sys.exit(0)
        if scenario == "ffmpeg_https_failure":
            sys.exit(1)
        context = ssl.create_default_context(cafile=ca)
        with urllib.request.urlopen(url, context=context, timeout=5) as response:
            assert response.read() == b"loopback fixture bytes\n"
        request = urllib.request.Request(url, headers={"Range": "bytes=9-15"})
        with urllib.request.urlopen(request, context=context, timeout=5) as response:
            assert response.status == 206
            assert response.read() == b"fixture"
PY
chmod +x "${runtime}/ffmpeg"
cat > "${TEST_ROOT}/fake.c" <<'EOF'
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct { int event_id; int error; uint64_t userdata; void *data; } event;
static int untrusted = 0;
static int is(const char *value) {
    const char *scenario = getenv("SCENARIO");
    return scenario && !strcmp(scenario, value);
}
void *mpv_create(void) { return (void *)1; }
int mpv_set_option_string(void *p, const char *key, const char *value) {
    if (!strcmp(key, "tls-verify") && strcmp(value, "yes")) return -1;
    if (!strcmp(key, "tls-ca-file")) untrusted = strstr(value, "wrong-ca.pem") != NULL;
    return is("bad_option") ? -1 : 0;
}
int mpv_initialize(void *p) { return 0; }
char *mpv_get_property_string(void *p, const char *key) {
    if (!strcmp(key, "decoder-list")) return strdup("[{\"codec\":\"ac4\"}]");
    if (is("mpv_no_https")) return strdup("mpv,http,tcp,tls");
    if (is("mpv_no_tls")) return strdup("mpv,http,https,tcp");
    if (is("mpv_https_near_match")) return strdup("mpv,http,httpsfoo,tcp,tls");
    if (is("mpv_tls_near_match")) return strdup("mpv,http,https,tcp,tlsfoo");
    if (is("mpv_whitespace")) return strdup("mpv, http, https \t, tcp, tls ");
    return strdup("mpv,http,https,tcp,tls");
}
unsigned long mpv_client_api_version(void) { return 2UL << 16; }
void mpv_free(void *p) { free(p); }
void mpv_terminate_destroy(void *p) {}
int mpv_command(void *p, const char **args) {
    if (strcmp(args[0], "loadfile") || strncmp(args[1], "https://127.0.0.1:", 18)) return -1;
    return is("load_error") ? -1 : 0;
}
event *mpv_wait_event(void *p, double timeout) {
    static event result;
    result.event_id = is("end_file") || (untrusted && !is("accept_untrusted_mpv")) ? 7 : 8;
    return &result;
}
EOF
cc -Wall -Wextra -Wno-unused-parameter -shared -fPIC \
    -o "${runtime}/lib/libmpv.so.2" "${TEST_ROOT}/fake.c"
for scenario in success mpv_whitespace no_https no_tls output_only ffmpeg_https_failure mpv_no_https mpv_no_tls mpv_https_near_match mpv_tls_near_match load_error end_file bad_option accept_untrusted_ffmpeg accept_untrusted_mpv; do
    status=0
    SCENARIO="${scenario}" bash "${ROOT}/scripts/verify-unix-runtime.sh" \
        "${runtime}" "${TEST_ROOT}/fixture.mp4" >"${TEST_ROOT}/verify.log" 2>&1 || status=$?
    expected_status=1
    case "${scenario}" in success|mpv_whitespace) expected_status=0 ;; esac
    if { [ "${expected_status}" -eq 0 ] && [ "${status}" -ne 0 ]; } \
        || { [ "${expected_status}" -ne 0 ] && [ "${status}" -eq 0 ]; }; then
        echo "Unexpected verifier status ${status}: ${scenario}" >&2
        cat "${TEST_ROOT}/verify.log"
        exit 1
    fi
    case "${scenario}" in
        success|mpv_whitespace) expected='HTTPS load verified' ;;
        no_https|output_only) expected='https input protocol missing' ;;
        no_tls) expected='tls input protocol missing' ;;
        ffmpeg_https_failure) expected='ffmpeg failed to decode HTTPS fixture' ;;
        mpv_no_https|mpv_no_tls|mpv_https_near_match|mpv_tls_near_match)
            expected='libmpv protocol-list must contain HTTPS and TLS' ;;
        load_error) expected='libmpv HTTPS loadfile failed' ;;
        end_file) expected='libmpv did not load the HTTPS fixture' ;;
        bad_option) expected='Cannot set probe option' ;;
        accept_untrusted_ffmpeg) expected='ffmpeg accepted an untrusted HTTPS fixture certificate' ;;
        accept_untrusted_mpv) expected='libmpv accepted an untrusted HTTPS fixture certificate' ;;
    esac
    grep -F "${expected}" "${TEST_ROOT}/verify.log" >/dev/null \
        || { cat "${TEST_ROOT}/verify.log"; exit 1; }
    echo "Verifier gate passed: ${scenario} (exit ${status})"
done
echo "Unix runtime regression harness passed."
