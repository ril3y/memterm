#!/bin/bash
# scripts/verify.sh — THE single verification entrypoint (TESTING.md §3.3).
# Humans and agents run nothing else to claim green. Pass criterion = grepped
# sentinels with matching step counts against the STAMPED dist artifact;
# exit codes are necessary, never sufficient. Writes
# dist/verify-report-<hash>.log — the only citable gate evidence.
#
# Usage: scripts/verify.sh [--allow-dirty]   (--allow-dirty TAINTS the report)
set -u
cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd)"

ALLOW_DIRTY=0
for arg in "$@"; do [ "$arg" = "--allow-dirty" ] && ALLOW_DIRTY=1; done

# ---------------------------------------------------------------- preflight
TAINT=""
DIRTY="$(git status --porcelain)"
if [ -n "$DIRTY" ]; then
    if [ "$ALLOW_DIRTY" = "1" ]; then
        TAINT="TAINTED: run with --allow-dirty on a dirty tree — NOT evidence about a committed artifact"
        echo "verify.sh: WARNING $TAINT" >&2
    else
        echo "verify.sh: FAIL preflight — working tree dirty (commit or stash, or pass --allow-dirty for a TAINTED run):"
        echo "$DIRTY"
        exit 1
    fi
fi
HEAD_HASH="$(git rev-parse --short HEAD)"
HEAD_FULL="$(git rev-parse HEAD)"

WORK="$(mktemp -d)"
LOG="$WORK/logs"; mkdir -p "$LOG"
export MEMTERM_PROBE_OUT="$WORK/evidence"; mkdir -p "$MEMTERM_PROBE_OUT"
GOLDEN="$REPO_ROOT/Tests/goldens/smoke-restore-geometry.txt"

OVERALL=0
RESULTS="$WORK/results.txt"; : > "$RESULTS"

note() { echo "$*"; echo "$*" >> "$RESULTS"; }

# check <gate> <log> <sentinel-regex> — a gate is green ONLY if its sentinel
# line is present (completion counts are embedded in the sentinels: PASS
# lines print steps=N/N with identical numerator/denominator by construction,
# and an ABORT/FAIL line marks any partial run).
check() {
    local name="$1" log="$2" regex="$3"
    if grep -qE "ABORT|-FAIL " "$log"; then
        note "GATE FAIL $name — FAIL/ABORT sentinel present ($(grep -E 'ABORT|-FAIL ' "$log" | head -1))"
        OVERALL=1
        tail -25 "$log" | sed 's/^/    /'
        return
    fi
    if grep -qE "$regex" "$log"; then
        note "GATE PASS $name — $(grep -E "$regex" "$log" | head -1)"
    else
        note "GATE FAIL $name — required sentinel /$regex/ absent (log: $log)"
        OVERALL=1
        tail -25 "$log" | sed 's/^/    /'
    fi
}

# ---------------------------------------------------------------- L1/L2
echo "== [1/8] swift test (L1 model truth + L2 headless seams)"
if swift test > "$LOG/swift-test.log" 2>&1; then
    TESTCOUNT="$(grep -cE " passed \(" "$LOG/swift-test.log" || true)"
    note "GATE PASS swift-test — $TESTCOUNT tests passed"
else
    note "GATE FAIL swift-test"
    OVERALL=1
    grep -E "error|failed" "$LOG/swift-test.log" | head -20 | sed 's/^/    /'
fi

# ---------------------------------------------------------------- firewall
echo "== [2/8] extension import firewall (structural CI backstop)"
scripts/check-extension-firewall.sh > "$LOG/firewall.log" 2>&1
check "extension-firewall" "$LOG/firewall.log" "FIREWALL-PASS "

# ---------------------------------------------------------------- artifact
echo "== [3/8] stamped release artifact (make-app.sh)"
if [ "$ALLOW_DIRTY" = "1" ]; then
    MEMTERM_ALLOW_DIRTY=1 scripts/make-app.sh > "$LOG/make-app.log" 2>&1
else
    scripts/make-app.sh > "$LOG/make-app.log" 2>&1
fi
if [ $? -ne 0 ]; then
    note "GATE FAIL make-app.sh"
    OVERALL=1
    tail -20 "$LOG/make-app.log" | sed 's/^/    /'
    # Without an artifact nothing downstream is meaningful.
    echo "verify.sh: cannot continue without dist/memterm.app"
    exit 1
fi
BIN="$REPO_ROOT/dist/memterm.app/Contents/MacOS/memterm"
BIN_SHA="$(shasum -a 256 "$BIN" | cut -d' ' -f1)"

# Founder rule: exactly ONE app build at dist/memterm.app.
APPCOUNT="$(find "$REPO_ROOT/dist" -maxdepth 1 -name "*.app" | wc -l | tr -d ' ')"
if [ "$APPCOUNT" = "1" ]; then
    note "GATE PASS single-artifact — dist holds exactly one .app"
else
    note "GATE FAIL single-artifact — $APPCOUNT .app bundles under dist/"
    OVERALL=1
fi

# ---------------------------------------------------------------- identity
echo "== [4/8] artifact identity (--version vs HEAD; no rebuild after this)"
VERSION_LINE="$("$BIN" --version)"
note "ARTIFACT $VERSION_LINE"
note "ARTIFACT sha256(post-codesign)=$BIN_SHA"
if echo "$VERSION_LINE" | grep -q "($HEAD_HASH)"; then
    note "GATE PASS identity — artifact reports HEAD $HEAD_HASH, clean"
elif [ "$ALLOW_DIRTY" = "1" ] && echo "$VERSION_LINE" | grep -q "($HEAD_HASH-dirty)"; then
    note "GATE PASS identity (TAINTED) — artifact reports $HEAD_HASH-dirty"
else
    note "GATE FAIL identity — artifact says '$VERSION_LINE', HEAD is $HEAD_HASH"
    OVERALL=1
fi

# ---------------------------------------------------------------- gates
echo "== [5/8] headless + perf gates against the dist binary"
CFGDIR="$WORK/configs"; mkdir -p "$CFGDIR"
: > "$CFGDIR/default.toml"
# Smoke and the smoke-save seeds get their OWN config file: the smoke run
# leaves quake style ON (spec 2026-10-02 §7: run 2 proves the mode comes
# back on the restored window), and probe worlds must not inherit that.
: > "$CFGDIR/smoke.toml"
printf 'window_opacity = 0.37\nwindow_blur = true\n' > "$CFGDIR/founder.toml"
printf 'workspace_bar = false\n' > "$CFGDIR/nobar.toml"
printf '[theme]\nbackground = "#ffffff"\nforeground = "#1d1f21"\ncursor = "#1d1f21"\n' > "$CFGDIR/light.toml"
printf '[theme]\nbackground = "#1d1f21"\nforeground = "#c5c8c6"\ncursor = "#c5c8c6"\n' > "$CFGDIR/dark.toml"

MEMTERM_CONFIG_PATH="$CFGDIR/default.toml" "$BIN" --config-dump > "$LOG/config-dump.log" 2>&1
check "config-dump" "$LOG/config-dump.log" "^config: "

"$BIN" --bench   > "$LOG/bench.log" 2>&1;  check "bench"   "$LOG/bench.log"   "BENCH-PASS "
"$BIN" --latency > "$LOG/latency.log" 2>&1; check "latency" "$LOG/latency.log" "LATENCY-PASS p95_total="
"$BIN" --flood   > "$LOG/flood.log" 2>&1;  check "flood"   "$LOG/flood.log"   "FLOOD-PASS worst_stall="

echo "== [6/8] smoke (reboot-restore promise, capture -> crash-sim -> restore)"
SMOKEDIR="$(mktemp -d)"
MEMTERM_STATE_DIR="$SMOKEDIR" MEMTERM_CONFIG_PATH="$CFGDIR/smoke.toml" \
    "$BIN" --smoke=save > "$LOG/smoke-save.log" 2>&1
check "smoke-save" "$LOG/smoke-save.log" "SMOKE-PASS run=save steps=([0-9]+)/\1"
MEMTERM_STATE_DIR="$SMOKEDIR" MEMTERM_CONFIG_PATH="$CFGDIR/smoke.toml" \
    MEMTERM_SMOKE_GOLDEN="$GOLDEN" \
    "$BIN" --smoke=verify > "$LOG/smoke-verify.log" 2>&1
check "smoke-verify" "$LOG/smoke-verify.log" "SMOKE-PASS run=verify steps=([0-9]+)/\1"
check "smoke-geometry-golden" "$LOG/smoke-verify.log" "SMOKE-GEOMETRY golden=match"
# Founder bug 2026-09-09 (duplicate window at launch): the seed carries a
# hidden-unparked workspace; launch must show exactly the active one and
# leave C journaled for a lazy resurrect on switch-in.
# hosts=1: the drop-down is the default window's own presentation now
# (spec 2026-10-02 §7), no separate panel host.
check "smoke-launch-visible" "$LOG/smoke-verify.log" "SMOKE-LAUNCH-VISIBLE hosts=1 visible=1 stray=0 c_restored=false"
check "smoke-lazy-resurrect" "$LOG/smoke-verify.log" "SMOKE-LAZY-RESURRECT c_tabs=1 visible=1 stray=0 "

# ------------------------------------------------------- relay preflight
# Task 12's remote-end-to-end probe leg dials a REAL local relay; it needs
# relay/dist built to do that. Build it when node is on PATH — the leg
# itself accepts a loud skip when it is not, so this preflight never fails
# a node-less machine, only a node-having one whose build breaks.
NODE_PRESENT=0
if command -v node > /dev/null 2>&1; then
    NODE_PRESENT=1
    if [ ! -d "$REPO_ROOT/relay/node_modules" ]; then
        npm --prefix "$REPO_ROOT/relay" ci > "$LOG/relay-npm-ci.log" 2>&1
    fi
    if npm --prefix "$REPO_ROOT/relay" run build > "$LOG/relay-build.log" 2>&1; then
        note "GATE PASS relay-build — relay/dist built for the remote-end-to-end probe leg"
    else
        note "GATE FAIL relay-build"
        OVERALL=1
        tail -20 "$LOG/relay-build.log" | sed 's/^/    /'
    fi
else
    note "relay-build skipped — node not on PATH (remote-end-to-end leg self-skips)"
fi

echo "== [7/8] UI probe: fresh / restored / observe + config matrix (+1 visible pass)"
probe() {  # probe <label> <mode> <configfile> <statedir(optional)> [visible]
    local label="$1" pmode="$2" cfg="$3" sdir="${4:-}" vis="${5:-}"
    local envs=(MEMTERM_UI_PROBE=1 "MEMTERM_PROBE_MODE=$pmode" "MEMTERM_CONFIG_PATH=$cfg")
    [ -n "$sdir" ] && envs+=("MEMTERM_STATE_DIR=$sdir")
    [ -n "$vis" ] && envs+=(MEMTERM_PROBE_VISIBLE=1)
    env "${envs[@]}" "$BIN" > "$LOG/probe-$label.log" 2>&1
    check "probe-$label" "$LOG/probe-$label.log" "UIPROBE-PASS steps=([0-9]+)/\1"
}

# fresh world, default config (quiet). The serial legs inside every probe
# pass run against a pty pair (never /dev/cu.*) — the MEMTERM_SERIAL_PROBE_PTY
# stand-in convention's harness-owned twin.
# Task 12: real local relay + headless Swift device client, end to end.
# The leg is opt-in by environment (controller ruling, 2026-09-20): its own
# relay-spin-up + pair/attach/echo/resize/kill/restart/revoke cycle is real
# per-invocation weight, so MEMTERM_PROBE_REMOTE=1 is set for exactly ONE
# fresh-mode probe invocation — this one — never for the config-matrix
# variants below. Strict on a node-having machine; a node-less one gets the
# leg's own loud skip instead (never a silent pass either way).
MEMTERM_PROBE_REMOTE=1 probe "fresh-default" fresh "$CFGDIR/default.toml"
if [ "$NODE_PRESENT" = "1" ]; then
    check "fresh-default-remote" "$LOG/probe-fresh-default.log" "UIPROBE-REMOTE paired=true listed=true attached=true echo_roundtrip=true resized=true reconnected=true revoked=true close_prunes=true bad_proof_denied=true"
else
    check "fresh-default-remote" "$LOG/probe-fresh-default.log" "UIPROBE-SKIP step=remote-end-to-end reason=node not on PATH"
fi

# restored world: seeded from a REAL --smoke=save capture, restored through
# the REAL restoreWindows() pipeline. Bugs 1 and 3's permanent gate.
SEED1="$(mktemp -d)"
MEMTERM_STATE_DIR="$SEED1" MEMTERM_CONFIG_PATH="$CFGDIR/smoke-seed1.toml" \
    "$BIN" --smoke=save > "$LOG/seed-restored.log" 2>&1
check "seed-for-restored" "$LOG/seed-restored.log" "SMOKE-PASS run=save steps=([0-9]+)/\1"
probe "restored-default" restored "$CFGDIR/default.toml" "$SEED1"

# observe: the side-effect quarantine — a pristine seed, zero fixtures.
SEED2="$(mktemp -d)"
MEMTERM_STATE_DIR="$SEED2" MEMTERM_CONFIG_PATH="$CFGDIR/smoke-seed2.toml" \
    "$BIN" --smoke=save > "$LOG/seed-observe.log" 2>&1
check "seed-for-observe" "$LOG/seed-observe.log" "SMOKE-PASS run=save steps=([0-9]+)/\1"
probe "observe" observe "$CFGDIR/default.toml" "$SEED2"

# config matrix, quiet (chip contrast asserted per config — bug 2's gate;
# founder-like = the exact opacity 0.37 + blur that shipped the escape).
probe "matrix-founder" fresh "$CFGDIR/founder.toml"
# Founder bug 2026-09-09 (translucent margin seam): the leg must MEASURE a
# match at 0.37, never skip; opaque configs skip by design.
check "matrix-founder-seam" "$LOG/probe-matrix-founder.log" "UIPROBE-SEAM-MODEL opacity=0.37 pane_alpha=0.00 window_alpha=0.37 cells_follow_opacity=true ok=true"
check "fresh-default-seam-skips" "$LOG/probe-fresh-default.log" "UIPROBE-SKIP step=translucent-ground-seam reason=window_opacity=1"
check "fresh-default-capture-cells" "$LOG/probe-fresh-default.log" "UIPROBE-CAPTURE-CELLS gap_ok=true nul=false"
# confirm_close_tab (founder 2026-09-09): the sheet was driven, the tab closed,
# and "Don't ask me again" persisted false.
check "fresh-default-close-confirm" "$LOG/probe-fresh-default.log" "UIPROBE-CLOSE-CONFIRM closed=true rows_forgotten=true setting_now=false saved_false=true"
check "fresh-default-cmdw-confirm" "$LOG/probe-fresh-default.log" "UIPROBE-CMDW-CONFIRM sheet=true cancelled=true tab_alive=true setting_kept_on=true"
# Founder 2026-09-21: a plain click on a parked chip must not unpark it.
check "fresh-default-parked-absent" "$LOG/probe-fresh-default.log" "UIPROBE-PARKED-ABSENT parked_in_store=true chip_view=false in_chip_frames=false open_chips=[1-9][0-9]* listed_under_parked=true"
# Founder memory spike 2026-09-21: the scrollback flush rebuilds only dirty panes.
check "fresh-default-scrollback-gate" "$LOG/probe-fresh-default.log" "UIPROBE-SCROLLBACK-GATE settle_calls=[0-9]+ rebuilt=1 of=[0-9]+ clean_after=true"
# Founder 2026-09-21 (442 MB of IOSurface behind hidden workspace windows):
# hiding a workspace's windows must give their GPU drawables back, and give
# the windows back unmoved and repainted on the way in. The leg FAILS with
# the release removed (measured), so this sentinel gates behavior, not luck.
check "fresh-default-hidden-surfaces" "$LOG/probe-fresh-default.log" "UIPROBE-HIDDEN-SURFACES before_mb=[0-9.]+ after_mb=[0-9.]+ released_mb=[0-9.]+ frames_stable=true"
# Quake-style drop-down (2026-09-09): shown at the configured frame, hidden
# off-edge with its tab live, journaled with its role, per-workspace.
# Founder 2026-09-19: an inline workspace rename must survive a chip-row refresh and a click into the field.
# Founder ask 2026-11-29: drag a tab onto a workspace chip to move it (sidebar axis).
check "fresh-default-sidebar-overflow-drop" "$LOG/probe-fresh-default.log" "UIPROBE-SIDEBAR-OVERFLOW-DROP button=true target_outside=true"
check "fresh-default-tab-drop-gear" "$LOG/probe-fresh-default.log" "UIPROBE-TAB-DROP-GEAR gear_outside=true bare_new=true"
# Founder ask 2026-11-29: Agents list (sidebar section + Window > Agents), needs-you first, click to jump.
check "fresh-default-agent-list" "$LOG/probe-fresh-default.log" "UIPROBE-AGENT-LIST first=true state=needs you menu_needs_you=true row_orange_px=[0-9]+ revealed=true last_row_reachable=true"
# Spec 2026-12-14: the Agents list folds by host (folded by default, host rows, one line per row).
check "fresh-default-agent-hosts" "$LOG/probe-fresh-default.log" "UIPROBE-AGENT-HOSTS folded=true host_row=true host_opens=true one_line=true menu_header=true header_constraints_stable=true"
# FR-66 agent mailbox end to end (zero PTY bytes to the recipient until it reads).
check "fresh-default-agent-mail" "$LOG/probe-fresh-default.log" "UIPROBE-AGENT-MAIL socket_0600=true recipient_zero_input=true badge=true read=true badge_cleared=true sender_status_read=true fifo_peek_and_take=true retry_wakes_nobody=true multi_message=true legacy_refused=true pause_cancelled_wait=true socket_gone_on_pause=true half_request_closed=true reenabled_healthy_client=true"
check "fresh-default-tab-drag-chip" "$LOG/probe-fresh-default.log" "UIPROBE-TAB-DRAG-CHIP highlighted=true moved=true cleared=true own_noop=true release_rechecked=true accent_px=[0-9]+ axis=vertical"
check "fresh-default-rename-survives" "$LOG/probe-fresh-default.log" "UIPROBE-RENAME-SURVIVES started=true after_refresh=true after_click=true"
# Founder bug 2026-11-29: a restored offer and an unavailable saved folder
# survive the capture poll, so a relaunch without ⌘R restores them again.
check "fresh-default-restore-carry" "$LOG/probe-fresh-default.log" "UIPROBE-RESTORE-CARRY adapter=claude offer=claude --resume [0-9a-f-]+ journaled_cwd=[^ ]+/unmounted/project live_cwd="
check "fresh-default-restore-carry-forget" "$LOG/probe-fresh-default.log" "UIPROBE-RESTORE-CARRY-FORGET resurrected=false journaled_cwd=[^ ]+ pending=nil "
check "fresh-default-restore-cd" "$LOG/probe-fresh-default.log" "UIPROBE-RESTORE-CD ssh_journaled=false pending=nil journaled_cwd=[^ ]+/elsewhere "
check "fresh-default-restore-cd-gesture" "$LOG/probe-fresh-default.log" "UIPROBE-RESTORE-CD-GESTURE armed_before=ssh -F ./project.conf prod typed=nothing pending_after=nil"
# Spec 2026-10-02 §7 (one window): the mode presents the SAME window with
# the same tabs, alone on screen; journals the resting frame with no role;
# ⌘N/Move Tab never make a second window; switches keep one window; legacy
# panel rows merge; real-slide races end right; mode off restores the window.
check "fresh-default-dropdown-show" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN show=true same_window=true tabs_before=([0-9]+) tabs_after=\1 visible_windows=1 .* expected_off=0.0 level_floating=true movable=false lights_hidden=true .*hotkey_registered=none"
check "fresh-default-dropdown-journal" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN journal_roles=\[\] "
check "fresh-default-dropdown-one-window" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN cmd_n_added_tabs=1 hosts=([0-9]+)/\1/\1 move_tab_enabled=false visible_windows=1"
check "fresh-default-dropdown-switch" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN switch_visible_windows=1 panel_ws_is_new=true old_window_normal_hidden=true "
check "fresh-default-dropdown-switch-back" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN switch_back visible_windows=1 panel_has_first_tab=true panel_showing=true"
check "fresh-default-dropdown-legacy-merge" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN legacy_hosts=1 legacy_tabs=2 panel=true roles_after_capture=\[\]"
check "fresh-default-dropdown-two-windows" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN two_windows panel_is_focused=true visible_after_enable=1 visible_after_active_click=1 key_is_panel=true"
check "fresh-default-dropdown-race-show" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN race_hide_show visible=true at_target=true "
check "fresh-default-dropdown-race-placement" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN race_placement_mid_slide visible=true at_new_target=true "
check "fresh-default-dropdown-race-off" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN race_hide_off visible=true panel=false "
check "fresh-default-dropdown-off" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN off_restores .* resizable=true closable=true level_normal=true movable=true lights=true toggle_noop=true"
# Spec 2026-10-02 §3/§7: the workspace sidebar, both sides, large chrome,
# overflow, and back on top.
check "fresh-default-sidebar-left" "$LOG/probe-fresh-default.log" "UIPROBE-SIDEBAR side=left .* columns=1 stacked=true gear_in_strip=true"
check "fresh-default-sidebar-right" "$LOG/probe-fresh-default.log" "UIPROBE-SIDEBAR side=right .* columns=1 stacked=true gear_in_strip=true"
check "fresh-default-sidebar-overflow" "$LOG/probe-fresh-default.log" "UIPROBE-SIDEBAR overflow=[1-9][0-9]* hidden_chips=[1-9][0-9]* title=false active_visible=true"
# Founder bug 2026-11-23: tab clicks only sometimes landed and a drag scrolled
# the strip (titlebar content inset on the top-row strip; first click spent
# on activation). Real sendEvent clicks near each tab's top edge, inactive
# app, plus a double-click rename — top bar, sidebar, drop-down.
check "fresh-default-tab-clicks-sidebar" "$LOG/probe-fresh-default.log" "UIPROBE-TABCLICK sidebar double_click_rename_sheet=true"
check "fresh-default-tab-clicks-dropdown" "$LOG/probe-fresh-default.log" "UIPROBE-TABCLICK dropdown-sidebar double_click_rename_sheet=true"
check "fresh-default-tab-strip-overflow" "$LOG/probe-fresh-default.log" "UIPROBE-TABCLICK dropdown-top-bar overflow_doc=[0-9]+ viewport=[0-9]+ overflow_scroll_x=[1-9][0-9]* overflow_scroll_y=0 back_x=0"
check "fresh-default-sidebar-top" "$LOG/probe-fresh-default.log" "UIPROBE-SIDEBAR back_to_top .* gear=true"
check "fresh-default-dropdown-size-typing" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN settings_typed_field=40 width_after_typing=0.4 "
check "fresh-default-dropdown-close-all" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN close_all_then_hotkey=true active_before=other panel_in_default=true tab_live=true "
check "fresh-default-dropdown-double-tap" "$LOG/probe-fresh-default.log" "UIPROBE-DROPDOWN double_tap_toggles=true slow_ignored=true shortcut_ignored=true other_key_ignored=true global_tap=false"
check "smoke-dropdown-restores" "$LOG/smoke-verify.log" "SMOKE-DROPDOWN restored_panels=1 visible_windows=1 panel_visible=true .* roles=\[\]"
probe "matrix-nobar"   fresh "$CFGDIR/nobar.toml"
check "matrix-nobar-skips" "$LOG/probe-matrix-nobar.log" "UIPROBE-SKIP step=chip-contrast-rendered reason=workspace_bar=false"
check "matrix-nobar-skips-centering" "$LOG/probe-matrix-nobar.log" "UIPROBE-SKIP step=chip-vertical-centering reason=workspace_bar=false"
check "matrix-nobar-skips-chipclick" "$LOG/probe-matrix-nobar.log" "UIPROBE-SKIP step=chip-click-rename-gate reason=workspace_bar=false"
check "matrix-nobar-skips-hierarchy" "$LOG/probe-matrix-nobar.log" "UIPROBE-SKIP step=chip-pill-hierarchy reason=workspace_bar=false"
# Appearance › Size scales the chrome (founder bug 2026-09-09): the leg
# must MEASURE a grown pill, never pass vacuously.
# Controller ruling (2026-09-20, Task 12): `bigSize` is a Double, so the
# probe prints "size=20.0", not "size=20" — this sentinel has been wrong
# since the 2026-09-09 ChromeMetrics commit (CI never runs verify.sh, so
# nothing caught it). Fixed to match the probe's real output, per ruling —
# the Swift print itself is untouched.
check "fresh-default-chrome-scales" "$LOG/probe-fresh-default.log" "UIPROBE-CHROME-SCALE size=20.0 tab_font=11.0->17.0 "
probe "matrix-light"   fresh "$CFGDIR/light.toml"
# The opt-in gate itself, measured: every OTHER fresh-mode probe leaves
# MEMTERM_PROBE_REMOTE unset and must self-skip rather than repeat the
# fresh-default leg's relay cycle.
check "matrix-light-remote-skips" "$LOG/probe-matrix-light.log" "UIPROBE-SKIP step=remote-end-to-end reason=MEMTERM_PROBE_REMOTE=unset"
probe "matrix-dark"    fresh "$CFGDIR/dark.toml"

# ONE visible pixel pass (founder-like config): on-screen windows, real
# fullscreen round-trip, and the composited probeWindowImage truths that
# cacheDisplay cannot see. This WILL briefly show windows on screen.
probe "visible-founder" fresh "$CFGDIR/founder.toml" "" visible

# ---------------------------------------------------------------- report
echo "== [8/8] report"
REPORT="$REPO_ROOT/dist/verify-report-$HEAD_HASH.log"
{
    echo "memterm verify report"
    echo "commit: $HEAD_FULL ($HEAD_HASH)"
    echo "date:   $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "artifact: $VERSION_LINE"
    echo "artifact sha256 (post-codesign): $BIN_SHA"
    [ -n "$TAINT" ] && echo "$TAINT"
    echo ""
    echo "== gate results"
    cat "$RESULTS"
    echo ""
    echo "== state-dir isolation (every automated run's own statement; none may be under ~/Library/Application Support/memterm)"
    grep -h -E "statedir=|SMOKE-STATE-DIR" "$LOG"/*.log | sort -u
    echo ""
    echo "== evidence screenshots ($MEMTERM_PROBE_OUT)"
    ls -1 "$MEMTERM_PROBE_OUT" 2>/dev/null || echo "(none)"
    echo ""
    echo "== classification (e5231a9 discipline)"
    if [ "$OVERALL" = "0" ]; then
        echo "no findings — all gates green against the stamped artifact"
    else
        echo "REAL-BUG-vs-PROBE-ONLY triage required for the FAIL gates above before any merge"
    fi
    echo ""
    echo "logs retained at: $LOG"
} > "$REPORT"

# Isolation self-check: the report must show no run against the real dir.
if grep -E "statedir=|SMOKE-STATE-DIR" "$LOG"/*.log | grep -q "Library/Application Support/memterm"; then
    echo "verify.sh: GATE FAIL isolation — a run touched the real state dir!" | tee -a "$REPORT"
    OVERALL=1
fi

echo ""
echo "report: $REPORT"
if [ "$OVERALL" = "0" ]; then
    echo "verify.sh: GREEN — all sentinels present against $VERSION_LINE"
else
    echo "verify.sh: RED — see $REPORT"
fi
exit $OVERALL
