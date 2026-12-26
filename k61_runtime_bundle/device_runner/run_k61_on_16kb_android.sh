#!/usr/bin/env bash
# GAMMON AI v0.11.0 - Phase K6.1 Hardened Android 15/16 16 KB Runtime Verification Runner (Addendum 03)
# Executes ONLY on a verified Android API 35 or API 36 arm64-v8a target with BOTH
# getconf PAGE_SIZE == 16384 AND sysconf(_SC_PAGESIZE) == 16384.
#
# Usage:
#   ./run_k61_on_16kb_android.sh [--verify-host-inputs] [--require-explicit-hashes] [WS_DIR] [K6_SO_DIR] [MODEL_PATH] [LIBCXX_PATH]
#   ./run_k61_on_16kb_android.sh --self-test-aggregate <results.tsv>
#   ./run_k61_on_16kb_android.sh --self-test-collect-cleanup <out_dir> <base_results.tsv>
#   ./run_k61_on_16kb_android.sh --list-required-tests
set -uo pipefail

# Authoritative Phase K6.1 required runtime test inventory (9 tests; partial TSV can never PASS)
REQUIRED_TEST_IDS=(
    "K61-PROBE-SHA"
    "K61-ENV-01"
    "K61-STAGE-SHA"
    "K61-DL-01"
    "K61-DL-02"
    "K61-DL-03"
    "K61-HARNESS-SUITE"
    "K61-CRASH-01"
    "K61-CLEANUP-01"
)
EXPECTED_TSV_HEADER=$'Test_ID\tStatus\tExit_Code\tLog_File\tCommand'

# Allow controlled ADB binary override strictly for negative/failure-path host self-tests
ADB_BIN="${K61_ADB_BIN:-adb}"

utc_now() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

is_required_test_id() {
    local target="$1" item
    for item in "${REQUIRED_TEST_IDS[@]}"; do
        if [ "$item" = "$target" ]; then
            return 0
        fi
    done
    return 1
}

classify_adb_failure() {
    local text="$1"
    if printf '%s' "$text" | grep -qiE 'no devices/emulators found|device offline|device not found|device.*not found'; then
        echo "DEVICE_DISCONNECTED"
    elif printf '%s' "$text" | grep -qiE 'permission denied|operation not permitted|eacces'; then
        echo "ACCESS_DENIED"
    elif printf '%s' "$text" | grep -qiE 'protocol fault|closed|broken pipe|cannot connect|transport|failed to connect|adb: error'; then
        echo "ADB_TRANSPORT_FAILURE"
    else
        echo "ADB_COMMAND_FAILURE"
    fi
}

# K61-ADD03-C-01: Mandatory test inventory and aggregate completeness
aggregate_results_tsv() {
    local tsv="$1"
    if [ ! -f "$tsv" ]; then
        echo "AGGREGATE_ERROR: MISSING_TSV ($tsv)"
        echo "AGGREGATE_VERDICT=INCOMPLETE_OR_MALFORMED"
        return 2
    fi
    if [ ! -s "$tsv" ]; then
        echo "AGGREGATE_ERROR: EMPTY_TSV ($tsv)"
        echo "AGGREGATE_COUNTS: PASS=0 FAIL=0 BLOCKED=0 NOT_EXECUTED=0 TOTAL=0"
        echo "AGGREGATE_VERDICT=INCOMPLETE_OR_MALFORMED"
        return 2
    fi

    local p=0 f=0 b=0 n=0 total=0
    local header_err=0 dup_count=0 unknown_status_count=0 unknown_id_count=0 malformed_row_count=0
    local line_no=0
    local -A seen_ids=()
    local line tid status rc logf cmd extra

    while IFS= read -r line || [ -n "$line" ]; do
        line_no=$((line_no + 1))
        line="${line%$'\r'}"
        if [ "$line_no" -eq 1 ]; then
            if [ "$line" != "$EXPECTED_TSV_HEADER" ]; then
                echo "AGGREGATE_ERROR: INVALID_HEADER (got='$line')"
                header_err=1
            fi
            continue
        fi
        [ -z "$line" ] && continue

        # Verify exact 5 tab-separated fields (4 tabs)
        local tab_char=$'\t'
        local tab_only="${line//[^$tab_char]/}"
        if [ "${#tab_only}" -ne 4 ]; then
            echo "AGGREGATE_ERROR: MALFORMED_COLUMN_COUNT line=$line_no (tabs=${#tab_only}, expected=4)"
            malformed_row_count=$((malformed_row_count + 1))
            continue
        fi

        IFS=$'\t' read -r tid status rc logf cmd <<< "$line"
        if [ -z "$tid" ] || [ -z "$status" ] || [ -z "$rc" ] || [ -z "$logf" ] || [ -z "$cmd" ]; then
            echo "AGGREGATE_ERROR: EMPTY_REQUIRED_FIELD line=$line_no"
            malformed_row_count=$((malformed_row_count + 1))
            continue
        fi

        if [ -n "${seen_ids[$tid]+x}" ]; then
            echo "AGGREGATE_ERROR: DUPLICATE_TEST_ID ($tid) at line=$line_no"
            dup_count=$((dup_count + 1))
        else
            seen_ids["$tid"]=1
        fi

        if ! is_required_test_id "$tid"; then
            echo "AGGREGATE_ERROR: UNKNOWN_TEST_ID ($tid) at line=$line_no"
            unknown_id_count=$((unknown_id_count + 1))
        fi

        total=$((total + 1))
        case "$status" in
            PASS) p=$((p + 1)) ;;
            FAIL) f=$((f + 1)) ;;
            BLOCKED) b=$((b + 1)) ;;
            "NOT EXECUTED") n=$((n + 1)) ;;
            *)
                echo "AGGREGATE_ERROR: UNKNOWN_STATUS ($status) for $tid at line=$line_no"
                unknown_status_count=$((unknown_status_count + 1))
                ;;
        esac
    done < "$tsv"

    local missing_ids=()
    local req_id
    for req_id in "${REQUIRED_TEST_IDS[@]}"; do
        if [ -z "${seen_ids[$req_id]+x}" ]; then
            missing_ids+=("$req_id")
        fi
    done
    local missing_count="${#missing_ids[@]}"
    if [ "$missing_count" -gt 0 ]; then
        echo "AGGREGATE_ERROR: MISSING_REQUIRED_TEST_IDS (${missing_ids[*]})"
    fi

    local executed=$((p + f))
    echo "AGGREGATE_COUNTS: PASS=$p FAIL=$f BLOCKED=$b NOT_EXECUTED=$n EXECUTED=$executed TOTAL=$total REQUIRED=${#REQUIRED_TEST_IDS[@]} MISSING=$missing_count"
    echo "AGGREGATE_INTEGRITY: HEADER_ERR=$header_err DUPLICATES=$dup_count UNKNOWN_STATUS=$unknown_status_count UNKNOWN_ID=$unknown_id_count MALFORMED_ROWS=$malformed_row_count"

    # Strict exit-code precedence:
    # 1. Any FAIL -> exit 1 (preserves runtime FAIL precedence over secondary evidence/blocked issues)
    if [ "$f" -gt 0 ]; then
        echo "AGGREGATE_VERDICT=FAILED"
        return 1
    fi

    # 2. Malformed evidence (bad header, duplicate ID, unknown status/ID, malformed row) -> exit 2
    if [ "$header_err" -gt 0 ] || [ "$dup_count" -gt 0 ] || [ "$unknown_status_count" -gt 0 ] || [ "$unknown_id_count" -gt 0 ] || [ "$malformed_row_count" -gt 0 ]; then
        echo "AGGREGATE_VERDICT=INCOMPLETE_OR_MALFORMED"
        return 2
    fi

    # 3. Valid BLOCKED without FAIL (and complete required inventory) -> exit 10
    if [ "$b" -gt 0 ] && [ "$missing_count" -eq 0 ]; then
        echo "AGGREGATE_VERDICT=BLOCKED"
        return 10
    fi

    # 4. Incomplete inventory or unexecuted tests without a valid BLOCKED classification -> exit 2
    if [ "$missing_count" -gt 0 ] || [ "$total" -eq 0 ] || [ "$n" -gt 0 ]; then
        echo "AGGREGATE_VERDICT=INCOMPLETE_OR_MALFORMED"
        return 2
    fi

    # 5. Complete required inventory with all PASS -> exit 0
    if [ "$p" -eq "${#REQUIRED_TEST_IDS[@]}" ] && [ "$b" -eq 0 ] && [ "$n" -eq 0 ]; then
        echo "AGGREGATE_VERDICT=PASSED"
        return 0
    fi

    echo "AGGREGATE_VERDICT=INCOMPLETE_OR_MALFORMED"
    return 2
}

record_result() {
    local tid="$1" status="$2" rc="$3" logf="$4" cmd="$5"
    printf "%s\t%s\t%s\t%s\t%s\n" "$tid" "$status" "$rc" "$logf" "$cmd" >> "$RESULTS_TSV"
}

# K61-ADD03-C-03: Explicit crash-evidence and cleanup classification (no silent || true)
CRASH_CLEANUP_DONE=0
collect_crash_and_cleanup() {
    if [ "$CRASH_CLEANUP_DONE" -eq 1 ]; then
        return 0
    fi
    CRASH_CLEANUP_DONE=1

    if [ "${ADB_READY:-0}" -ne 1 ]; then
        return 0
    fi

    local audit_log="$OUT_DIR/K61-CRASH-01_collection_audit.log"
    local logcat_file="$OUT_DIR/K61-CRASH-01_logcat_bounded.log"
    local tomb_file="$OUT_DIR/K61-CRASH-01_tombstones_post.log"
    local cleanup_file="$OUT_DIR/K61_cleanup.log"

    local logcat_status="NOT_RUN"
    local logcat_rc="N/A"
    local tomb_status="NOT_RUN"
    local tomb_rc="N/A"
    local cleanup_status="NOT_RUN"
    local cleanup_rc="N/A"

    echo "=== K6.1 CRASH EVIDENCE & CLEANUP AUDIT ===" > "$audit_log"

    # Step A: Timestamp-bounded logcat (NEVER clears global logcat)
    local ts_lc
    ts_lc=$(utc_now)
    if [ -n "${START_TS:-}" ]; then
        local lc_cmd="$ADB_BIN logcat -d -v time -T '$START_TS' linker:V DEBUG:V tombstoned:V libc:W '*:F'"
        "$ADB_BIN" logcat -d -v time -T "$START_TS" linker:V DEBUG:V tombstoned:V libc:W '*:F' > "$logcat_file" 2>&1
        logcat_rc=$?
        if [ "$logcat_rc" -eq 0 ]; then
            logcat_status="COLLECTED"
        else
            local lc_txt
            lc_txt=$(cat "$logcat_file" 2>/dev/null)
            logcat_status=$(classify_adb_failure "$lc_txt")
        fi
        {
            echo "OP=LOGCAT_BOUNDED"
            echo "TIMESTAMP_UTC=$ts_lc"
            echo "COMMAND=$lc_cmd"
            echo "EXIT_CODE=$logcat_rc"
            echo "EVIDENCE_PATH=$logcat_file"
            echo "CLASSIFICATION=$logcat_status"
            echo ""
        } >> "$audit_log"
    else
        logcat_status="MISSING_START_TIMESTAMP"
        logcat_rc="1"
        {
            echo "OP=LOGCAT_BOUNDED"
            echo "TIMESTAMP_UTC=$ts_lc"
            echo "COMMAND=NONE"
            echo "EXIT_CODE=1"
            echo "EVIDENCE_PATH=$logcat_file"
            echo "CLASSIFICATION=MISSING_START_TIMESTAMP"
            echo ""
        } >> "$audit_log"
    fi

    # Step B: Post-execution tombstone check (inaccessible tombstones -> ACCESS_DENIED, never NO_CRASH)
    local ts_tb
    ts_tb=$(utc_now)
    local tb_cmd="$ADB_BIN shell \"ls -la /data/tombstones 2>&1\""
    "$ADB_BIN" shell "ls -la /data/tombstones 2>&1" > "$tomb_file" 2>&1
    tomb_rc=$?
    local tb_txt
    tb_txt=$(cat "$tomb_file" 2>/dev/null)
    if [ "$tomb_rc" -eq 0 ]; then
        if printf '%s' "$tb_txt" | grep -qiE 'permission denied|operation not permitted|eacces'; then
            tomb_status="ACCESS_DENIED"
        else
            tomb_status="COLLECTED"
        fi
    else
        tomb_status=$(classify_adb_failure "$tb_txt")
    fi
    {
        echo "OP=TOMBSTONES_POST"
        echo "TIMESTAMP_UTC=$ts_tb"
        echo "COMMAND=$tb_cmd"
        echo "EXIT_CODE=$tomb_rc"
        echo "EVIDENCE_PATH=$tomb_file"
        echo "CLASSIFICATION=$tomb_status"
        if [ "$tomb_status" = "ACCESS_DENIED" ]; then
            echo "NOTE=INACCESSIBLE_TOMBSTONES_IS_A_LIMITATION_NOT_PROOF_OF_NO_CRASH"
        fi
        echo ""
    } >> "$audit_log"

    # Classify K61-CRASH-01 honestly
    local crash_tsv_status="FAIL"
    local crash_tsv_rc="1"
    if [ "$logcat_status" = "COLLECTED" ] && [ "$tomb_status" = "COLLECTED" ]; then
        crash_tsv_status="PASS"
        crash_tsv_rc="0"
    elif [ "$logcat_status" = "COLLECTED" ] && [ "$tomb_status" = "ACCESS_DENIED" ]; then
        crash_tsv_status="BLOCKED"
        crash_tsv_rc="10"
    else
        crash_tsv_status="FAIL"
        crash_tsv_rc="1"
    fi
    echo "K61-CRASH-01_SUMMARY: LOGCAT=$logcat_status TOMBSTONES=$tomb_status VERDICT=$crash_tsv_status" >> "$audit_log"

    # Step C: Device cleanup verification
    local ts_cl
    ts_cl=$(utc_now)
    local cl_cmd="$ADB_BIN shell \"rm -rf '$DEV_ROOT' && test ! -e '$DEV_ROOT' && echo CLEANUP_OK\""
    "$ADB_BIN" shell "rm -rf '$DEV_ROOT' && test ! -e '$DEV_ROOT' && echo CLEANUP_OK" > "$cleanup_file" 2>&1
    cleanup_rc=$?
    local cl_txt
    cl_txt=$(cat "$cleanup_file" 2>/dev/null)
    if [ "$cleanup_rc" -eq 0 ] && printf '%s' "$cl_txt" | grep -q 'CLEANUP_OK'; then
        cleanup_status="CLEANUP_OK"
    else
        local cl_fail_kind
        cl_fail_kind=$(classify_adb_failure "$cl_txt")
        if [ "$cl_fail_kind" = "DEVICE_DISCONNECTED" ] || [ "$cl_fail_kind" = "ADB_TRANSPORT_FAILURE" ]; then
            cleanup_status="$cl_fail_kind"
        else
            cleanup_status="CLEANUP_FAILED"
        fi
    fi
    {
        echo "OP=DEVICE_CLEANUP"
        echo "TIMESTAMP_UTC=$ts_cl"
        echo "COMMAND=$cl_cmd"
        echo "EXIT_CODE=$cleanup_rc"
        echo "EVIDENCE_PATH=$cleanup_file"
        echo "CLASSIFICATION=$cleanup_status"
        echo ""
    } >> "$audit_log"

    local cleanup_tsv_status="FAIL"
    local cleanup_tsv_rc="$cleanup_rc"
    if [ "$cleanup_status" = "CLEANUP_OK" ]; then
        cleanup_tsv_status="PASS"
        cleanup_tsv_rc="0"
    else
        cleanup_tsv_status="FAIL"
        [ "$cleanup_tsv_rc" -eq 0 ] && cleanup_tsv_rc="1"
    fi

    if [ -n "${RESULTS_TSV:-}" ] && [ -f "$RESULTS_TSV" ]; then
        record_result "K61-CRASH-01" "$crash_tsv_status" "$crash_tsv_rc" "K61-CRASH-01_collection_audit.log" "logcat=$logcat_status tombstones=$tomb_status"
        record_result "K61-CLEANUP-01" "$cleanup_tsv_status" "$cleanup_tsv_rc" "K61_cleanup.log" "cleanup=$cleanup_status"
    fi
}

# CLI Utility / Self-Test Modes
if [ "${1:-}" = "--list-required-tests" ]; then
    printf "%s\n" "${REQUIRED_TEST_IDS[@]}"
    exit 0
fi

if [ "${1:-}" = "--self-test-aggregate" ]; then
    aggregate_results_tsv "${2:-}"
    exit $?
fi

if [ "${1:-}" = "--self-test-collect-cleanup" ]; then
    OUT_DIR="${2:-}"
    BASE_TSV="${3:-}"
    if [ -z "$OUT_DIR" ] || [ ! -f "$BASE_TSV" ]; then
        echo "SELF_TEST_ERROR: usage --self-test-collect-cleanup <out_dir> <base_results.tsv>" >&2
        exit 2
    fi
    mkdir -p "$OUT_DIR"
    RESULTS_TSV="$OUT_DIR/K61_selftest_results.tsv"
    cp "$BASE_TSV" "$RESULTS_TSV"
    DEV_ROOT="/data/local/tmp/gammon_k61_harness"
    START_TS="12-26 00:00:00.000"
    ADB_READY=1
    collect_crash_and_cleanup
    cat "$OUT_DIR/K61-CRASH-01_collection_audit.log"
    aggregate_results_tsv "$RESULTS_TSV"
    exit $?
fi

VERIFY_ONLY=0
REQUIRE_EXPLICIT=0
while [ $# -gt 0 ]; do
    case "$1" in
        --verify-host-inputs) VERIFY_ONLY=1; shift ;;
        --require-explicit-hashes) REQUIRE_EXPLICIT=1; shift ;;
        *) break ;;
    esac
done

WS_DIR="${1:-GAMMON_AI_PHASE_K6_1_WORKSPACE}"
K6_SO_DIR="${2:-GAMMON_AI_PHASE_K6_WORKSPACE/BUILD_TRACK_C_NDK_R27C}"
MODEL_PATH="${3:-gammon_v094_work/research/v0100_neural_evaluator_spike/extracted/sl_s13_cubeful.dcfn}"
LIBCXX_PATH="${4:-$WS_DIR/runtime_deps/libc++_shared.so}"

# Authoritative immutable expected SHA-256 hashes (probe & harness unchanged from Addendum 02)
DEFAULT_PROBE_SHA="13baf28fdae090876d78ed554bc69efa55fd6fcbfcd15955e142c6d18c512a8d"
DEFAULT_HARNESS_SHA="ef4f7a9a4baf3d21dba4133203b8f4d574b1a82c7bb9cf2872f0abf326415c6d"
EXPECTED_SO_SHARED_SHA="d7b29a6cabfdccfd50aae267e241ba03b702fab2402342ee4284133fd473b2ff"
EXPECTED_SO_STATIC_SHA="b6d4a5b44f78b88f310cb41d282104eccf6f711be18b08501ea84eabf6292869"
EXPECTED_LIBCXX_SHA="f9992c4ba6b7c5a716e3a202fceb1ce029d6a2b0605838ac6b3219f489dd7970"
EXPECTED_MODEL_SHA="37fe7c598f82e99f035afa568db827cbb234ed0fe96e78c15d7cc2db16b42c87"

# ${VAR-default} (NOT :-) ensures empty string "" is NEVER silently defaulted
if [ "$REQUIRE_EXPLICIT" -eq 1 ]; then
    EXPECTED_PROBE_SHA="${K61_EXPECTED_PROBE_SHA-}"
    EXPECTED_HARNESS_SHA="${K61_EXPECTED_HARNESS_SHA-}"
else
    EXPECTED_PROBE_SHA="${K61_EXPECTED_PROBE_SHA-$DEFAULT_PROBE_SHA}"
    EXPECTED_HARNESS_SHA="${K61_EXPECTED_HARNESS_SHA-$DEFAULT_HARNESS_SHA}"
fi

PROBE_BIN="$WS_DIR/build_out/k61_dlopen_probe"
HARNESS_BIN="$WS_DIR/build_out/k61_loader_harness"
SO_SHARED="$K6_SO_DIR/libk60_isolated_dcfn_load.so"
SO_STATIC="$K6_SO_DIR/libk60_isolated_dcfn_load_staticcxx.so"

OUT_DIR="${K61_OUT_DIR:-$WS_DIR/raw_evidence/device_run}"
RESULTS_TSV="$OUT_DIR/K61_runtime_results.tsv"
DEV_ROOT="/data/local/tmp/gammon_k61_harness"
START_TS=""
ADB_READY=0

mkdir -p "$OUT_DIR"
printf "%s\n" "$EXPECTED_TSV_HEADER" > "$RESULTS_TSV"

is_valid_sha256() {
    [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

verify_file_sha() {
    local label="$1" path="$2" expected="$3"
    if ! is_valid_sha256 "$expected"; then
        echo "[FAIL] $label: MISSING_OR_INVALID_EXPECTED_SHA256 (got='$expected')"
        return 1
    fi
    if [ ! -f "$path" ]; then
        echo "[FAIL] $label: MISSING_FILE ($path)"
        return 1
    fi
    local actual
    actual=$(sha256sum "$path" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        echo "[FAIL] $label: SHA256_MISMATCH actual=$actual expected=$expected ($path)"
        return 1
    fi
    echo "[OK] $label: $actual ($path)"
    return 0
}

# 0. Strict Host Pre-Staging Verification (ALL 6 binary & model inputs MUST exist and match 64-hex SHA-256)
HOST_CHECK_LOG="$OUT_DIR/K61_host_pre_staging_sha256.log"
HOST_OK=1
{
    echo "=== K6.1 HOST PRE-STAGING SHA-256 VERIFICATION (ALL 6 INPUTS REQUIRED) ==="
    verify_file_sha "k61_dlopen_probe" "$PROBE_BIN" "$EXPECTED_PROBE_SHA" || HOST_OK=0
    verify_file_sha "k61_loader_harness" "$HARNESS_BIN" "$EXPECTED_HARNESS_SHA" || HOST_OK=0
    verify_file_sha "libk60_isolated_dcfn_load.so" "$SO_SHARED" "$EXPECTED_SO_SHARED_SHA" || HOST_OK=0
    verify_file_sha "libk60_isolated_dcfn_load_staticcxx.so" "$SO_STATIC" "$EXPECTED_SO_STATIC_SHA" || HOST_OK=0
    verify_file_sha "sl_s13_cubeful.dcfn" "$MODEL_PATH" "$EXPECTED_MODEL_SHA" || HOST_OK=0
    verify_file_sha "libc++_shared.so" "$LIBCXX_PATH" "$EXPECTED_LIBCXX_SHA" || HOST_OK=0
} > "$HOST_CHECK_LOG" 2>&1

cat "$HOST_CHECK_LOG"
if [ "$HOST_OK" -ne 1 ]; then
    echo "HOST_PRE_STAGING_VERIFICATION=FAILED" >&2
    exit 3
fi
if [ "$VERIFY_ONLY" -eq 1 ]; then
    echo "HOST_PRE_STAGING_VERIFICATION=PASS (all 6/6 inputs verified; verify-only mode, no Android execution attempted)"
    exit 0
fi

# Safety-net trap for abnormal termination (normal flow invokes collect_crash_and_cleanup before aggregation)
trap collect_crash_and_cleanup EXIT

record_remaining_not_executed() {
    local reason_log="$1" reason_msg="$2"
    shift 2
    local skipped
    for skipped in "$@"; do
        record_result "$skipped" "NOT EXECUTED" "N/A" "$reason_log" "$reason_msg"
    done
}

# 1. Check ADB availability
if ! command -v "$ADB_BIN" >/dev/null 2>&1; then
    echo "BLOCKED: adb not found on host ($ADB_BIN)" | tee "$OUT_DIR/K61-ENV-01_gate_verdict.log"
    record_result "K61-ENV-01" "BLOCKED" "127" "K61-ENV-01_gate_verdict.log" "command -v $ADB_BIN"
    record_remaining_not_executed "K61-ENV-01_gate_verdict.log" "prerequisite K61-ENV-01 blocked (adb missing)" \
        K61-PROBE-SHA K61-STAGE-SHA K61-DL-01 K61-DL-02 K61-DL-03 K61-HARNESS-SUITE K61-CRASH-01 K61-CLEANUP-01
    aggregate_results_tsv "$RESULTS_TSV"
    exit $?
fi

"$ADB_BIN" devices -l > "$OUT_DIR/K61-ENV-01_adb_devices.log" 2>&1
if ! "$ADB_BIN" get-state >/dev/null 2>&1; then
    echo "BLOCKED: no active adb device/emulator connected" | tee "$OUT_DIR/K61-ENV-01_gate_verdict.log"
    record_result "K61-ENV-01" "BLOCKED" "1" "K61-ENV-01_adb_devices.log" "$ADB_BIN get-state"
    record_remaining_not_executed "K61-ENV-01_gate_verdict.log" "prerequisite K61-ENV-01 blocked (no active adb target)" \
        K61-PROBE-SHA K61-STAGE-SHA K61-DL-01 K61-DL-02 K61-DL-03 K61-HARNESS-SUITE K61-CRASH-01 K61-CLEANUP-01
    aggregate_results_tsv "$RESULTS_TSV"
    exit $?
fi
ADB_READY=1

# 2. Capture pre-run timestamp & tombstone state (NEVER call adb logcat -c)
START_TS=$("$ADB_BIN" shell "date '+%m-%d %H:%M:%S.000'" | tr -d '\r')
echo "START_TS=$START_TS" > "$OUT_DIR/K61-CRASH-01_timestamps.log"
"$ADB_BIN" shell "ls -la /data/tombstones 2>&1" > "$OUT_DIR/K61-CRASH-01_tombstones_pre.log" 2>&1
PRE_TOMB_RC=$?
echo "PRE_TOMBSTONES_EXIT_CODE=$PRE_TOMB_RC" >> "$OUT_DIR/K61-CRASH-01_timestamps.log"

# 3. K61-ADD03-C-02: Verify device-side k61_dlopen_probe SHA-256 BEFORE first execution
PROBE_VERIFY_LOG="$OUT_DIR/K61-PROBE-SHA_device_verify.log"
PROBE_DEV_PATH="$DEV_ROOT/env_probe/k61_dlopen_probe"
{
    echo "=== K61-PROBE-SHA: DEVICE-SIDE PROBE VERIFICATION BEFORE FIRST EXECUTION ==="
    echo "TIMESTAMP_UTC=$(utc_now)"
    echo "EXPECTED_SHA256=$EXPECTED_PROBE_SHA"
} > "$PROBE_VERIFY_LOG"

"$ADB_BIN" shell "rm -rf '$DEV_ROOT' && mkdir -p '$DEV_ROOT/env_probe'" >> "$PROBE_VERIFY_LOG" 2>&1
MKDIR_RC=$?
"$ADB_BIN" push "$PROBE_BIN" "$PROBE_DEV_PATH" >> "$PROBE_VERIFY_LOG" 2>&1
PUSH_RC=$?
"$ADB_BIN" shell "chmod 0755 '$PROBE_DEV_PATH'" >> "$PROBE_VERIFY_LOG" 2>&1
CHMOD_RC=$?

PROBE_SHA_CMD="$ADB_BIN shell \"sha256sum '$PROBE_DEV_PATH' 2>&1\""
PROBE_SHA_RAW=$("$ADB_BIN" shell "sha256sum '$PROBE_DEV_PATH' 2>&1" | tr -d '\r')
PROBE_SHA_RC=$?
PROBE_OBSERVED_SHA=$(printf '%s\n' "$PROBE_SHA_RAW" | awk 'NR==1 {print $1}')

{
    echo "MKDIR_EXIT_CODE=$MKDIR_RC"
    echo "PUSH_EXIT_CODE=$PUSH_RC"
    echo "CHMOD_EXIT_CODE=$CHMOD_RC"
    echo "VERIFY_COMMAND=$PROBE_SHA_CMD"
    echo "VERIFY_EXIT_CODE=$PROBE_SHA_RC"
    echo "RAW_OUTPUT=$PROBE_SHA_RAW"
    echo "OBSERVED_SHA256=${PROBE_OBSERVED_SHA:-MISSING}"
} >> "$PROBE_VERIFY_LOG"

if [ "$MKDIR_RC" -ne 0 ] || [ "$PUSH_RC" -ne 0 ] || [ "$CHMOD_RC" -ne 0 ] || [ "$PROBE_SHA_RC" -ne 0 ] || [ "$PROBE_OBSERVED_SHA" != "$EXPECTED_PROBE_SHA" ]; then
    echo "K61-PROBE-SHA=FAIL | REASON=DEVICE_PROBE_SHA256_MISMATCH_OR_TRANSFER_ERROR | PROBE_EXECUTION_BLOCKED" | tee -a "$PROBE_VERIFY_LOG"
    record_result "K61-PROBE-SHA" "FAIL" "1" "K61-PROBE-SHA_device_verify.log" "$PROBE_SHA_CMD"
    record_remaining_not_executed "K61-PROBE-SHA_device_verify.log" "blocked by K61-PROBE-SHA verification failure" \
        K61-ENV-01 K61-STAGE-SHA K61-DL-01 K61-DL-02 K61-DL-03 K61-HARNESS-SUITE
    collect_crash_and_cleanup
    aggregate_results_tsv "$RESULTS_TSV"
    exit $?
fi

echo "K61-PROBE-SHA=PASS | OBSERVED_SHA256=$PROBE_OBSERVED_SHA" >> "$PROBE_VERIFY_LOG"
record_result "K61-PROBE-SHA" "PASS" "0" "K61-PROBE-SHA_device_verify.log" "$PROBE_SHA_CMD"

# 4. Strict K61-ENV-01 Gate: API 35/36 ONLY, arm64-v8a ONLY, getconf==16384 AND sysconf==16384, storage>=100000KB
SDK=$("$ADB_BIN" shell getprop ro.build.version.sdk | tr -d '\r')
REL=$("$ADB_BIN" shell getprop ro.build.version.release | tr -d '\r')
ABI=$("$ADB_BIN" shell getprop ro.product.cpu.abi | tr -d '\r')
FP=$("$ADB_BIN" shell getprop ro.build.fingerprint | tr -d '\r')
GETCONF_PS=$("$ADB_BIN" shell 'if command -v getconf >/dev/null 2>&1; then getconf PAGE_SIZE; else echo GETCONF_UNAVAILABLE; fi' | tr -d '\r')
DF_OUT=$("$ADB_BIN" shell "df -k /data/local/tmp" | tr -d '\r')
AVAIL_KB=$(printf "%s\n" "$DF_OUT" | awk 'NR==2 {print $4}')
ID_Z=$("$ADB_BIN" shell "id -Z 2>&1" | tr -d '\r')

{
    echo "ANDROID_RELEASE=$REL"
    echo "ANDROID_SDK=$SDK"
    echo "PRIMARY_ABI=$ABI"
    echo "BUILD_FINGERPRINT=$FP"
    echo "GETCONF_PAGE_SIZE=$GETCONF_PS"
    echo "AVAIL_KB_DATA_LOCAL_TMP=${AVAIL_KB:-UNKNOWN}"
    echo "SELINUX_ID=$ID_Z"
    echo "STORAGE_DF:"
    echo "$DF_OUT"
} > "$OUT_DIR/K61-ENV-01_device_props.log"

# Execute verified Probe ONLY after K61-PROBE-SHA passed
timeout 30s "$ADB_BIN" shell "'$PROBE_DEV_PATH' --mode=pagesize_only" \
    > "$OUT_DIR/K61-ENV-01_sysconf_probe.log" 2>&1
SYSCONF_RC=$?
SYSCONF_PS=$(awk -F= '/^SYSCONF_SC_PAGESIZE=/{print $2}' "$OUT_DIR/K61-ENV-01_sysconf_probe.log" | tr -d '\r')

REJECT_REASONS=""
if [ "$SDK" != "35" ] && [ "$SDK" != "36" ]; then
    REJECT_REASONS="${REJECT_REASONS}SDK_NOT_35_OR_36(got=$SDK); "
fi
if [ "$ABI" != "arm64-v8a" ]; then
    REJECT_REASONS="${REJECT_REASONS}ABI_NOT_ARM64_V8A(got=$ABI); "
fi
if [ "$GETCONF_PS" != "16384" ]; then
    REJECT_REASONS="${REJECT_REASONS}GETCONF_PAGE_SIZE_NOT_16384(got=$GETCONF_PS); "
fi
if [ "$SYSCONF_RC" -ne 0 ] || [ "$SYSCONF_PS" != "16384" ]; then
    REJECT_REASONS="${REJECT_REASONS}SYSCONF_PAGESIZE_NOT_16384(got=${SYSCONF_PS:-EMPTY},rc=$SYSCONF_RC); "
fi
if ! [[ "${AVAIL_KB:-0}" =~ ^[0-9]+$ ]] || [ "${AVAIL_KB:-0}" -lt 100000 ]; then
    REJECT_REASONS="${REJECT_REASONS}STORAGE_LT_100000KB(got=${AVAIL_KB:-UNKNOWN}); "
fi

if [ -n "$REJECT_REASONS" ]; then
    echo "K61-ENV-01=BLOCKED | REASONS: $REJECT_REASONS" | tee "$OUT_DIR/K61-ENV-01_gate_verdict.log"
    record_result "K61-ENV-01" "BLOCKED" "10" "K61-ENV-01_gate_verdict.log" "API 35/36 + arm64-v8a + getconf/sysconf==16384"
    record_remaining_not_executed "K61-ENV-01_gate_verdict.log" "gated by K61-ENV-01" \
        K61-STAGE-SHA K61-DL-01 K61-DL-02 K61-DL-03 K61-HARNESS-SUITE
    collect_crash_and_cleanup
    aggregate_results_tsv "$RESULTS_TSV"
    exit $?
fi

echo "K61-ENV-01=PASS | SDK=$SDK ABI=$ABI GETCONF=$GETCONF_PS SYSCONF=$SYSCONF_PS AVAIL_KB=$AVAIL_KB" \
    | tee "$OUT_DIR/K61-ENV-01_gate_verdict.log"
record_result "K61-ENV-01" "PASS" "0" "K61-ENV-01_gate_verdict.log" "API 35/36 + arm64-v8a + getconf/sysconf==16384"

# 5. Stage isolated runtime directories & enforce 9-copy post-staging on-device SHA-256 integrity
"$ADB_BIN" shell "mkdir -p '$DEV_ROOT/shared_env' '$DEV_ROOT/static_env' '$DEV_ROOT/isolated_no_cxx' '$DEV_ROOT/models'"
"$ADB_BIN" push "$PROBE_BIN" "$DEV_ROOT/shared_env/k61_dlopen_probe" > /dev/null
"$ADB_BIN" push "$HARNESS_BIN" "$DEV_ROOT/shared_env/k61_loader_harness" > /dev/null
"$ADB_BIN" push "$LIBCXX_PATH" "$DEV_ROOT/shared_env/libc++_shared.so" > /dev/null
"$ADB_BIN" push "$SO_SHARED" "$DEV_ROOT/shared_env/libk60_isolated_dcfn_load.so" > /dev/null

"$ADB_BIN" push "$PROBE_BIN" "$DEV_ROOT/static_env/k61_dlopen_probe" > /dev/null
"$ADB_BIN" push "$SO_STATIC" "$DEV_ROOT/static_env/libk60_isolated_dcfn_load_staticcxx.so" > /dev/null

"$ADB_BIN" push "$PROBE_BIN" "$DEV_ROOT/isolated_no_cxx/k61_dlopen_probe" > /dev/null
"$ADB_BIN" push "$SO_SHARED" "$DEV_ROOT/isolated_no_cxx/libk60_isolated_dcfn_load.so" > /dev/null

"$ADB_BIN" push "$MODEL_PATH" "$DEV_ROOT/models/sl_s13_cubeful.dcfn" > /dev/null
"$ADB_BIN" shell "chmod 0755 '$DEV_ROOT/shared_env/k61_dlopen_probe' '$DEV_ROOT/shared_env/k61_loader_harness' '$DEV_ROOT/static_env/k61_dlopen_probe' '$DEV_ROOT/isolated_no_cxx/k61_dlopen_probe'"

verify_device_sha() {
    local dev_path="$1" expected="$2"
    local actual
    actual=$("$ADB_BIN" shell "sha256sum '$dev_path' 2>/dev/null" | awk '{print $1}' | tr -d '\r')
    if [ "$actual" = "$expected" ]; then
        echo "[MATCH] $dev_path | $actual" >> "$OUT_DIR/K61_device_staged_sha256.log"
        return 0
    fi
    echo "[MISMATCH] $dev_path | actual=${actual:-MISSING} expected=$expected" >> "$OUT_DIR/K61_device_staged_sha256.log"
    return 1
}

echo "=== POST-STAGING ON-DEVICE SHA-256 VERIFICATION (9 COPIES) ===" > "$OUT_DIR/K61_device_staged_sha256.log"
STAGE_SHARED_OK=1
verify_device_sha "$DEV_ROOT/shared_env/k61_dlopen_probe" "$EXPECTED_PROBE_SHA" || STAGE_SHARED_OK=0
verify_device_sha "$DEV_ROOT/shared_env/k61_loader_harness" "$EXPECTED_HARNESS_SHA" || STAGE_SHARED_OK=0
verify_device_sha "$DEV_ROOT/shared_env/libc++_shared.so" "$EXPECTED_LIBCXX_SHA" || STAGE_SHARED_OK=0
verify_device_sha "$DEV_ROOT/shared_env/libk60_isolated_dcfn_load.so" "$EXPECTED_SO_SHARED_SHA" || STAGE_SHARED_OK=0

STAGE_STATIC_OK=1
verify_device_sha "$DEV_ROOT/static_env/k61_dlopen_probe" "$EXPECTED_PROBE_SHA" || STAGE_STATIC_OK=0
verify_device_sha "$DEV_ROOT/static_env/libk60_isolated_dcfn_load_staticcxx.so" "$EXPECTED_SO_STATIC_SHA" || STAGE_STATIC_OK=0

STAGE_ISOLATED_OK=1
verify_device_sha "$DEV_ROOT/isolated_no_cxx/k61_dlopen_probe" "$EXPECTED_PROBE_SHA" || STAGE_ISOLATED_OK=0
verify_device_sha "$DEV_ROOT/isolated_no_cxx/libk60_isolated_dcfn_load.so" "$EXPECTED_SO_SHARED_SHA" || STAGE_ISOLATED_OK=0

STAGE_MODEL_OK=1
verify_device_sha "$DEV_ROOT/models/sl_s13_cubeful.dcfn" "$EXPECTED_MODEL_SHA" || STAGE_MODEL_OK=0

if [ "$STAGE_SHARED_OK" -eq 1 ] && [ "$STAGE_STATIC_OK" -eq 1 ] && [ "$STAGE_ISOLATED_OK" -eq 1 ] && [ "$STAGE_MODEL_OK" -eq 1 ]; then
    record_result "K61-STAGE-SHA" "PASS" "0" "K61_device_staged_sha256.log" "post-staging sha256sum 9/9"
else
    record_result "K61-STAGE-SHA" "FAIL" "1" "K61_device_staged_sha256.log" "post-staging sha256sum mismatch"
fi

# 6. Non-fail-fast per-test execution with explicit exit-code capture & staging integrity gating
run_step() {
    local tid="$1" timeout_s="$2" logname="$3" shell_cmd="$4"
    local logpath="$OUT_DIR/$logname"
    {
        echo "TEST_ID=$tid"
        echo "TIMESTAMP_UTC=$(utc_now)"
        echo "COMMAND=$shell_cmd"
    } > "$logpath"
    timeout "${timeout_s}s" "$ADB_BIN" shell "$shell_cmd" >> "$logpath" 2>&1
    local rc=$?
    echo "EXIT_CODE=$rc" >> "$logpath"
    if [ "$rc" -eq 0 ]; then
        record_result "$tid" "PASS" "$rc" "$logname" "$shell_cmd"
    else
        record_result "$tid" "FAIL" "$rc" "$logname" "$shell_cmd"
    fi
}

if [ "$STAGE_SHARED_OK" -eq 1 ]; then
    run_step "K61-DL-01" 60 "K61-DL-01_shared_dlopen.log" \
        "cd '$DEV_ROOT/shared_env' && LD_LIBRARY_PATH='$DEV_ROOT/shared_env' ./k61_dlopen_probe --mode=shared '$DEV_ROOT/shared_env/libk60_isolated_dcfn_load.so'"
else
    record_result "K61-DL-01" "NOT EXECUTED" "N/A" "K61_device_staged_sha256.log" "gated by shared_env staging integrity failure"
fi

if [ "$STAGE_STATIC_OK" -eq 1 ]; then
    run_step "K61-DL-02" 60 "K61-DL-02_static_dlopen.log" \
        "cd '$DEV_ROOT/static_env' && env -u LD_LIBRARY_PATH ./k61_dlopen_probe --mode=static '$DEV_ROOT/static_env/libk60_isolated_dcfn_load_staticcxx.so'"
else
    record_result "K61-DL-02" "NOT EXECUTED" "N/A" "K61_device_staged_sha256.log" "gated by static_env staging integrity failure"
fi

if [ "$STAGE_ISOLATED_OK" -eq 1 ]; then
    run_step "K61-DL-03" 60 "K61-DL-03_missing_cxx_dlopen.log" \
        "cd '$DEV_ROOT/isolated_no_cxx' && env -u LD_LIBRARY_PATH ./k61_dlopen_probe --mode=isolated_missing_cxx '$DEV_ROOT/isolated_no_cxx/libk60_isolated_dcfn_load.so'"
else
    record_result "K61-DL-03" "NOT EXECUTED" "N/A" "K61_device_staged_sha256.log" "gated by isolated_no_cxx staging integrity failure"
fi

if [ "$STAGE_SHARED_OK" -eq 1 ] && [ "$STAGE_MODEL_OK" -eq 1 ]; then
    run_step "K61-HARNESS-SUITE" 240 "K61_loader_harness_run.log" \
        "cd '$DEV_ROOT/shared_env' && LD_LIBRARY_PATH='$DEV_ROOT/shared_env' ./k61_loader_harness '$DEV_ROOT/models' 'sl_s13_cubeful.dcfn' '$EXPECTED_MODEL_SHA'"
else
    record_result "K61-HARNESS-SUITE" "NOT EXECUTED" "N/A" "K61_device_staged_sha256.log" "gated by shared_env/models staging integrity failure"
fi

# 7. Collect crash evidence and perform verified cleanup BEFORE final aggregation
collect_crash_and_cleanup

# 8. Aggregate complete authoritative inventory and propagate exact exit code
aggregate_results_tsv "$RESULTS_TSV"
FINAL_RC=$?
exit "$FINAL_RC"
