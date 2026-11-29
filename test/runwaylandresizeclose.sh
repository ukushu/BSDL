#!/usr/bin/env bash
set -euo pipefail

: "${DEPATH_BIN:?set DEPATH_BIN to the DePath executable}"
: "${POINTER_PROBE:?set POINTER_PROBE to keyboard-switcher-probe}"
: "${SDL3_PREFIX:?set SDL3_PREFIX to the BSDL install prefix}"

test_dir=$(mktemp -d "${TMPDIR:-/tmp}/bsdl-wayland-resize-close.XXXXXX")
runtime_dir="$test_dir/runtime"
config_dir="$test_dir/config"
app_pid=
compositor_pid=
renderer=${WLR_RENDERER:-vulkan}

cleanup() {
	local status=$?
	if (( status != 0 )); then
		for log in "$test_dir/client.log" "$test_dir/pointer.log" "$test_dir/compositor.log"; do
			if [[ -f "$log" ]]; then
				echo "--- $log ---" >&2
				tail -n 40 "$log" >&2
				if [[ "$log" == *compositor.log ]]; then
					grep -n -B 12 -A 8 -Ei 'fatal error|assertion|failed \*\*\*|protocol error' "$log" | tail -n 80 >&2 || true
				fi
			fi
		done
	fi
	[[ -z "$app_pid" ]] || kill "$app_pid" 2>/dev/null || true
	[[ -z "$app_pid" ]] || wait "$app_pid" 2>/dev/null || true
	if [[ -n "$compositor_pid" ]]; then
		local compositor_state compositor_status
		compositor_state=$(ps -o stat= -p "$compositor_pid" 2>/dev/null || true)
		if [[ -z "$compositor_state" || "$compositor_state" == Z* ]]; then
			if wait "$compositor_pid"; then compositor_status=0; else compositor_status=$?; fi
			echo "DePath exited before test cleanup (status=$compositor_status)" >&2
			if (( status == 0 )); then
				tail -n 40 "$test_dir/compositor.log" >&2
				status=1
			fi
		else
			kill "$compositor_pid" 2>/dev/null || true
			if wait "$compositor_pid"; then compositor_status=0; else compositor_status=$?; fi
			if (( compositor_status != 0 && compositor_status != 143 )); then
				echo "DePath exited unexpectedly during cleanup (status=$compositor_status)" >&2
				if (( status == 0 )); then
					tail -n 40 "$test_dir/compositor.log" >&2
					status=1
				fi
			fi
		fi
		compositor_pid=
	fi
	if [[ "${KEEP_TEST_ARTIFACTS:-0}" == 1 ]]; then
		echo "test artifacts: $test_dir" >&2
	else
		rm -rf "$test_dir"
	fi
	exit "$status"
}
trap cleanup EXIT INT TERM

mkdir -p "$runtime_dir" "$config_dir/DePath"
chmod 700 "$runtime_dir"
refresh_millihz=10000
if [[ "${BSDL_TEST_RESIZE_COALESCE:-0}" == 1 ]]; then
	refresh_millihz=1000
fi
printf '{"layouts":{},"modes":{"HEADLESS-1":{"width":1024,"height":768,"refreshMilliHz":%s}},"primaryMonitor":null}\n' "$refresh_millihz" \
	>"$config_dir/DePath/monitors.json"
printf '{"centerNewWindows":true}\n' >"$config_dir/DePath/window-placement.json"

cc -I"$SDL3_PREFIX/include" "$(dirname "$0")/testwaylandresizeclose.c" \
	-L"$SDL3_PREFIX/lib" -Wl,-rpath,"$SDL3_PREFIX/lib" -lSDL3 \
	-o "$test_dir/testwaylandresizeclose"

DEPATH_DISABLE_XWAYLAND=1 DEPATH_ENABLE_EIS=0 DEPATH_ENABLE_TEST_VIRTUAL_POINTER=1 \
	DEPATH_TEST_WINDOW_PLACEMENT=1 DEPATH_TEST_WINDOW_INTERACTIONS=1 \
	DEPATH_TRACE_WINDOW_ORIGINS=1 XDG_RUNTIME_DIR="$runtime_dir" XDG_CONFIG_HOME="$config_dir" \
	WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=1 WLR_RENDERER="$renderer" \
	"$DEPATH_BIN" >"$test_dir/compositor.log" 2>&1 &
compositor_pid=$!

for _ in $(seq 1 200); do
	[[ -S "$runtime_dir/wayland-0" ]] && break
	kill -0 "$compositor_pid" 2>/dev/null || { cat "$test_dir/compositor.log"; exit 1; }
	sleep 0.05
done
[[ -S "$runtime_dir/wayland-0" ]] || { cat "$test_dir/compositor.log"; exit 1; }

XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=wayland-0 SDL_VIDEODRIVER=wayland \
	BSDL_TEST_RESIZE_COALESCE="${BSDL_TEST_RESIZE_COALESCE:-0}" \
	BSDL_TEST_RESIZE_NO_CHANGE="${BSDL_TEST_RESIZE_NO_CHANGE:-0}" \
	SDL_WAYLAND_RESIZE_TRACE=1 \
	BSDL_EXPECTED_RESIZE_WIDTH=368 \
	LD_LIBRARY_PATH="$SDL3_PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
	WAYLAND_DEBUG=client "$test_dir/testwaylandresizeclose" >"$test_dir/client.log" 2>&1 &
app_pid=$!

for _ in $(seq 1 200); do
	grep -q '^RESIZE_CLOSE_READY$' "$test_dir/client.log" && break
	kill -0 "$app_pid" 2>/dev/null || { cat "$test_dir/client.log"; exit 1; }
	sleep 0.05
done
grep -q '^RESIZE_CLOSE_READY$' "$test_dir/client.log" || { cat "$test_dir/client.log"; exit 1; }
if [[ "${SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR:-0}" == 1 ]]; then
	grep -q 'libdecor' "/proc/$app_pid/maps" || {
		echo "BSDL did not load libdecor for the requested resize-close run" >&2
		exit 1
	}
fi

placement=
for _ in $(seq 1 100); do
	placement=$(python3 - "$test_dir/compositor.log" <<'PY'
import re, sys
for line in reversed(open(sys.argv[1], encoding="utf-8").read().splitlines()):
    if "WINDOW_PLACEMENT title=BSDL resize close probe " in line:
        fields = dict(re.findall(r"(x|y|outerWidth|outerHeight)=(-?\d+)", line))
        if len(fields) == 4:
            print(*(fields[key] for key in ("x", "y", "outerWidth", "outerHeight")))
            break
PY
)
	[[ -n "$placement" ]] && break
	sleep 0.05
done
[[ -n "$placement" ]] || { cat "$test_dir/client.log" "$test_dir/compositor.log"; exit 1; }
read -r x y outer_width outer_height <<<"$placement"

if [[ "${BSDL_TEST_RESIZE_COALESCE:-0}" == 1 ]]; then
	mapfile -t path_args < <(python3 - "$((x + outer_width))" "$((x + outer_width + 48))" \
		"$((y + outer_height / 2))" <<'PY'
import sys
start, end, y = map(int, sys.argv[1:])
for index in range(1, 41):
    x = round(start + (end - start) * index / 40)
    print(x)
    print(y)
PY
	)
	XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=wayland-0 \
		"$POINTER_PROBE" --drag-path "$((x + outer_width))" "$((y + outer_height / 2))" \
		1024 768 "${path_args[@]}" >"$test_dir/pointer.log" 2>&1
elif [[ "${BSDL_TEST_RESIZE_NO_CHANGE:-0}" == 1 ]]; then
	XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=wayland-0 \
		"$POINTER_PROBE" --drag-path "$((x + outer_width))" "$((y + outer_height / 2))" \
		1024 768 "$((x + outer_width + 1))" "$((y + outer_height / 2))" \
		"$((x + outer_width))" "$((y + outer_height / 2))" \
		>"$test_dir/pointer.log" 2>&1
else
	XDG_RUNTIME_DIR="$runtime_dir" WAYLAND_DISPLAY=wayland-0 \
		"$POINTER_PROBE" --drag-from-to "$((x + outer_width))" "$((y + outer_height / 2))" \
		"$((x + outer_width + 48))" "$((y + outer_height / 2))" 1024 768 500 \
		>"$test_dir/pointer.log" 2>&1
fi

wait "$app_pid"
app_pid=
marker=RESIZE_CLOSE_DESTROY
if [[ "${BSDL_TEST_RESIZE_COALESCE:-0}" == 1 ]]; then
	marker=RESIZE_COALESCE_DESTROY
elif [[ "${BSDL_TEST_RESIZE_NO_CHANGE:-0}" == 1 ]]; then
	marker=RESIZE_NO_CHANGE_PASS
fi
if [[ "${BSDL_TEST_RESIZE_NO_CHANGE:-0}" == 1 ]]; then
	grep -Eq '^RESIZE_NO_CHANGE_PASS size=320x240 events=[0-9]+$' "$test_dir/client.log" || {
		cat "$test_dir/client.log" "$test_dir/pointer.log" "$test_dir/compositor.log"
		exit 1
	}
	grep -q 'DEPATH_TEST_WINDOW_RESIZE_BEGIN ' "$test_dir/compositor.log" || {
		echo "no-size pointer gesture did not enter interactive resize" >&2
		exit 1
	}
elif ! grep -Eq "^${marker} size=([3-9][0-9]{2}|[1-9][0-9]{3,})x[0-9]+" "$test_dir/client.log"; then
	cat "$test_dir/client.log" "$test_dir/pointer.log" "$test_dir/compositor.log"
	exit 1
fi
python3 - "$test_dir/client.log" "${BSDL_TEST_RESIZE_COALESCE:-0}" \
	"${BSDL_TEST_RESIZE_NO_CHANGE:-0}" "$test_dir/compositor.log" <<'PY'
import os, re, sys
coalesce = sys.argv[2] == "1"
no_change = sys.argv[3] == "1"
libdecor = os.environ.get("SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR") == "1"
compositor_log = sys.argv[4]
pending = set()
callback_configures = {}
callback_request_times = {}
max_callback_delay_ms = 0.0
max_configures_per_callback = 0
max_resize_applications_per_interval = 0
resize_applications_in_interval = 0
last_configure = None
latest_received_serial = {}
acknowledgements = {}
applications = {}
latest_toplevel_configure = None
surface_configures = []
last_frame_done_callback = None
replacement_callback_request = None
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
marker = ("RESIZE_COALESCE_DESTROY " if coalesce else
          "RESIZE_NO_CHANGE_PASS " if no_change else "RESIZE_CLOSE_DESTROY ")
for index, line in enumerate(lines):
    timestamp = re.match(r"\[\s*(\d+(?:\.\d+)?)\]", line)
    request = re.search(r"-> wl_surface@\d+\.frame\(new id wl_callback@(\d+)\)", line)
    done = re.search(r"wl_callback@(\d+)\.done\(", line)
    configure = re.search(r"xdg_surface@(\d+)\.configure\((?:serial=)?(\d+)\)", line)
    ack = re.search(r"-> xdg_surface@(\d+)\.ack_configure\((?:serial=)?(\d+)\)", line)
    application = re.search(
        r"SDL_WAYLAND_RESIZE apply source=(frame_done|configure) window=\d+ serial=(\d+) resizing=(\d+)", line)
    toplevel_configure = re.search(
        r"xdg_toplevel@\d+\.configure\((-?\d+), (-?\d+), array\[(\d+)\]\)", line)
    if toplevel_configure:
        latest_toplevel_configure = tuple(map(int, toplevel_configure.groups()))
    if request:
        pending.add(request.group(1))
        callback_configures[request.group(1)] = 0
        if timestamp:
            callback_request_times[request.group(1)] = float(timestamp.group(1))
        if last_frame_done_callback is not None and replacement_callback_request is None:
            replacement_callback_request = index
    if configure:
        last_configure = (configure.group(1), configure.group(2), index)
        latest_received_serial[configure.group(1)] = configure.group(2)
        surface_configures.append((*last_configure, latest_toplevel_configure))
        for callback in pending:
            callback_configures[callback] += 1
    if ack:
        if latest_received_serial.get(ack.group(1)) != ack.group(2):
            raise SystemExit(f"acknowledged stale configure serial {ack.group(2)} after "
                             f"newer serial {latest_received_serial.get(ack.group(1))}")
        acknowledgements[(ack.group(1), ack.group(2))] = index
    if application:
        serial = application.group(2)
        ack_index = max((ack_index for (_, ack_serial), ack_index in acknowledgements.items()
                         if ack_serial == serial), default=None)
        if ack_index is None or ack_index >= index:
            raise SystemExit(f"geometry for configure serial {serial} was applied before its acknowledgement")
        applications[serial] = index
        if application.group(3) == "1":
            resize_applications_in_interval += 1
        if application.group(1) == "frame_done":
            if replacement_callback_request is None or replacement_callback_request >= ack_index:
                raise SystemExit("next wl_surface.frame was not requested before acknowledging callback geometry")
            last_frame_done_callback = None
            replacement_callback_request = None
    if done:
        if done.group(1) in callback_configures:
            last_frame_done_callback = done.group(1)
            replacement_callback_request = None
            if timestamp and done.group(1) in callback_request_times:
                max_callback_delay_ms = max(
                    max_callback_delay_ms,
                    float(timestamp.group(1)) - callback_request_times.pop(done.group(1)))
            max_configures_per_callback = max(max_configures_per_callback,
                                               callback_configures.pop(done.group(1)))
            max_resize_applications_per_interval = max(
                max_resize_applications_per_interval, resize_applications_in_interval)
            resize_applications_in_interval = 0
        pending.discard(done.group(1))
    if line.startswith(marker):
        if not no_change and not pending:
            raise SystemExit("window closed without an outstanding Wayland frame callback")
        if pending:
            print(f"destroyed with pending wl_callback@{sorted(pending)[-1]}")
        if not last_configure or (last_configure[0], last_configure[1]) not in acknowledgements:
            raise SystemExit(f"latest configure serial was not acknowledged before close: {last_configure}")
        first_interactive = next((entry for entry in surface_configures
                                  if entry[3] == (320, 240, 8)), None)
        if not first_interactive:
            raise SystemExit("the trace did not include the first interactive resize-state configure")
        first_ack = acknowledgements.get((first_interactive[0], first_interactive[1]))
        following_configure = next((entry[2] for entry in surface_configures
                                    if entry[2] > first_interactive[2]), index)
        if first_ack is None or first_ack >= following_configure:
            raise SystemExit(f"first interactive resize serial {first_interactive[1]} "
                             "was not acknowledged before the next configure")
        if coalesce:
            if max_callback_delay_ms < 500:
                raise SystemExit(f"frame callbacks were not delayed: max observed interval was {max_callback_delay_ms:.1f} ms")
            max_configures_per_callback = max(
                [max_configures_per_callback, *callback_configures.values()])
            if max_configures_per_callback < 3:
                raise SystemExit(f"only {max_configures_per_callback} configure events arrived during a pending frame callback")
            if not last_configure or (last_configure[0], last_configure[1]) not in acknowledgements:
                raise SystemExit(f"latest configure serial was not acknowledged: {last_configure}")
            ack_index = acknowledgements[(last_configure[0], last_configure[1])]
            apply_index = applications.get(last_configure[1])
            if not libdecor and (apply_index is None or apply_index < ack_index):
                raise SystemExit(f"latest configure serial {last_configure[1]} was not applied after acknowledgement")
            if not any(re.search(r"-> wl_surface@\d+\.commit\(\)", candidate)
                       for candidate in lines[(apply_index if apply_index is not None else ack_index) + 1:index]):
                raise SystemExit("no surface commit followed the acknowledgement of the latest configure serial")
            max_resize_applications_per_interval = max(
                max_resize_applications_per_interval, resize_applications_in_interval)
            if max_resize_applications_per_interval > 2:
                raise SystemExit(f"{max_resize_applications_per_interval} interactive geometry applications occurred in one frame-callback interval")
            applied = "acknowledged and committed" if libdecor else "acknowledged, applied, and committed"
            geometry_count = "handled by libdecor" if libdecor else str(max_resize_applications_per_interval)
            callback_order = ("libdecor xdg ack/commit checked" if libdecor else
                              "next wl_surface.frame requested before callback geometry acknowledgement")
            print(f"coalesced {max_configures_per_callback} configure events; latest serial "
                  f"{last_configure[1]} was {applied}; "
                  f"max interactive geometry applications per callback interval: {geometry_count}; "
                  f"{callback_order}; "
                  f"first interactive serial {first_interactive[1]} was acknowledged promptly; "
                  f"max callback interval {max_callback_delay_ms:.1f} ms")
        else:
            print(f"first interactive serial {first_interactive[1]} and latest serial "
                  f"{last_configure[1]} were acknowledged before close")
        break
else:
    raise SystemExit("resize-close event was not recorded")
if no_change:
    server_lines = open(compositor_log, encoding="utf-8").read().splitlines()
    initial = next((re.search(r"DEPATH_TEST_WINDOW_FRAME_COMMIT .* x=(-?\d+) y=(-?\d+) "
                               r"width=(\d+) height=(\d+)", line)
                    for line in server_lines if "DEPATH_TEST_WINDOW_FRAME_COMMIT " in line), None)
    frames = [re.search(r"frame=(-?\d+),(-?\d+) (\d+)x(\d+)", line)
              for line in server_lines if "DEPATH_TEST_WINDOW_RESIZE_FRAME " in line]
    if not initial or not frames or frames[-1] is None or frames[-1].groups() != initial.groups():
        raise SystemExit(f"no-size gesture changed compositor geometry: "
                         f"initial={None if not initial else initial.groups()} "
                         f"resize_frames={[None if frame is None else frame.groups() for frame in frames]}")
    print(f"no-size resize gesture preserved outer frame {initial.group(1)},{initial.group(2)} "
          f"{initial.group(3)}x{initial.group(4)} across {len(frames)} resize calculations")
PY
kill -0 "$compositor_pid"
if grep -Eqi 'protocol error|assertion failed|use-after-free|segmentation fault' \
	"$test_dir/client.log" "$test_dir/compositor.log"; then
	cat "$test_dir/client.log" "$test_dir/compositor.log"
	exit 1
fi

kill -TERM "$compositor_pid" 2>/dev/null || true
if wait "$compositor_pid"; then
	compositor_status=0
else
	compositor_status=$?
fi
compositor_pid=
if (( compositor_status != 0 )); then
	cat "$test_dir/compositor.log"
	echo "DePath exited with status $compositor_status after resize lifecycle" >&2
	exit 1
fi

echo "BSDL Wayland resize lifecycle passed with ${renderer}: $(grep "^${marker}" "$test_dir/client.log" | tail -1)"
echo "DePath remained alive through resize lifecycle"
