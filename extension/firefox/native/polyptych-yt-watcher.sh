#!/usr/bin/env bash
# Watches for polyptych YouTube requests, downloads the video, and launches polyptych.
set -uo pipefail

export PATH="@runtime_path@:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin"

REQUEST="/tmp/polyptych-yt-request"
STATUS="/tmp/polyptych-yt-status"
RESOLVE_STDOUT="/tmp/polyptych-yt-resolve-stdout.txt"
RESOLVE_STDERR="/tmp/polyptych-yt-resolve-stderr.txt"
YTDL_DIR="/tmp/polyptych-downloads"
POLYPTYCH="@polyptych_bin@"
if [ "${POLYPTYCH:0:1}" = "@" ]; then
    POLYPTYCH="/run/current-system/sw/bin/polyptych"
fi

ZEN_DIR="$HOME/Library/Application Support/zen"

# Pick the active Zen profile from profiles.ini instead of guessing with a glob:
# stale profile directories (and their old cookies) make yt-dlp fail.
ZEN_PROFILE=""
if [ -f "$ZEN_DIR/profiles.ini" ]; then
    ZEN_PROFILE_PATH=$(awk -F= '
        /^\[/ {
            if (in_profile && is_default && path != "") { print path; found=1; exit }
            in_profile = ($0 ~ /^\[Profile[0-9]+\]/)
            is_default = 0
            path = ""
            next
        }
        in_profile && $1 == "Default" && $2 == "1" { is_default = 1 }
        in_profile && $1 == "Path" { path = substr($0, index($0, "=") + 1) }
        END {
            if (!found && in_profile && is_default && path != "") print path
        }
    ' "$ZEN_DIR/profiles.ini")
    if [ -n "$ZEN_PROFILE_PATH" ]; then
        case "$ZEN_PROFILE_PATH" in
            /*) ZEN_PROFILE="$ZEN_PROFILE_PATH" ;;
            *) ZEN_PROFILE="$ZEN_DIR/$ZEN_PROFILE_PATH" ;;
        esac
    fi
fi

# Fallback: newest cookies database if profiles.ini is missing or has no default.
if [ -z "$ZEN_PROFILE" ] || [ ! -f "$ZEN_PROFILE/cookies.sqlite" ]; then
    newest_cookies=$(ls -t "$ZEN_DIR/Profiles/"*/cookies.sqlite 2>/dev/null | head -1)
    if [ -n "$newest_cookies" ]; then
        ZEN_PROFILE=$(dirname "$newest_cookies")
    else
        ZEN_PROFILE=""
    fi
fi

YTDL_OPTS=()
if [ -n "$ZEN_PROFILE" ]; then
    YTDL_OPTS=("--cookies-from-browser" "firefox:$ZEN_PROFILE")
fi
# Don't force a single YouTube player client: web_safari now returns no formats
# for some videos (SABR-only), while yt-dlp's default client selection works.


mkdir -p "$YTDL_DIR"
echo "idle|0|" > "$STATUS"

write_status() {
    echo "$1" > "$STATUS"
}

log_resolve_failure() {
    local failed_url="$1"
    local exit_code="$2"
    {
        echo "=== $(date) ==="
        echo "Resolve failed for: $failed_url"
        echo "Profile: ${ZEN_PROFILE:-none}"
        echo "yt-dlp exit: $exit_code"
        echo "--- stdout ---"
        cat "$RESOLVE_STDOUT" 2>/dev/null
        echo "--- stderr ---"
        cat "$RESOLVE_STDERR" 2>/dev/null
    } >> /tmp/polyptych-watcher-debug.log
}

# Measure EBU R128 loudness for the two-pass loudnorm filter.
# loudnorm runs single-threaded and a full 2-hour video takes ~6 minutes, so
# long files are measured from five 60-second segments (10/30/50/70/90% of
# the duration) instead. That takes ~15s and lands within ~0.5 LU of the full
# measurement for typical YouTube audio.
measure_loudness() {
    local file="$1"
    local duration
    duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$file" 2>/dev/null | head -1)

    if awk -v d="$duration" 'BEGIN { exit !(d > 300) }' 2>/dev/null; then
        local offsets
        offsets=$(awk -v d="$duration" 'BEGIN {
            for (i = 1; i <= 5; i++) {
                o = int(((2 * i - 1) / 10) * (d - 60));
                if (o < 0) o = 0;
                printf "%s%d", (i > 1 ? " " : ""), o;
            }
        }')
        local -a ss
        read -r -a ss <<< "$offsets"
        ffmpeg -hide_banner -nostats \
            -ss "${ss[0]}" -t 60 -i "$file" \
            -ss "${ss[1]}" -t 60 -i "$file" \
            -ss "${ss[2]}" -t 60 -i "$file" \
            -ss "${ss[3]}" -t 60 -i "$file" \
            -ss "${ss[4]}" -t 60 -i "$file" \
            -filter_complex '[0:a][1:a][2:a][3:a][4:a]concat=n=5:v=0:a=1,loudnorm=I=-14:LRA=11:print_format=json' \
            -vn -f null - 2>&1
    else
        ffmpeg -hide_banner -nostats -i "$file" \
            -af 'loudnorm=I=-14:LRA=11:print_format=json' \
            -vn -f null - 2>&1
    fi | python3 -c "
import sys, json
text = sys.stdin.read()
in_json = False
buf = ''
for line in text.split('\n'):
    if '{' in line and not in_json:
        in_json = True
        buf = line[line.index('{'):]
    elif in_json:
        buf += '\n' + line
        if '}' in line:
            buf = buf.rstrip(',')
            data = json.loads(buf)
            result = {k: data[k] for k in ['input_i','input_lra','input_tp','input_thresh']}
            print(json.dumps(result))
            break
"
}

# Open a file with polyptych and bring the app to the foreground
open_file() {
    echo "=== $(date) ===" >> /tmp/polyptych-watcher-debug.log
    echo "Opening: $1" >> /tmp/polyptych-watcher-debug.log
    open -a polyptych "$1" >> /tmp/polyptych-watcher-debug.log 2>&1; echo "first open: exit=$?" >> /tmp/polyptych-watcher-debug.log
    open -a polyptych >> /tmp/polyptych-watcher-debug.log 2>/dev/null; echo "second open: exit=$?" >> /tmp/polyptych-watcher-debug.log
    sleep 2
    pgrep -x polyptych >> /tmp/polyptych-watcher-debug.log 2>&1 && echo "polyptych: running" >> /tmp/polyptych-watcher-debug.log || echo "polyptych: NOT running" >> /tmp/polyptych-watcher-debug.log
}

while true; do
    if [ -f "$REQUEST" ]; then
        url=$(head -1 "$REQUEST")
        rm -f "$REQUEST"

        if [ -z "$url" ]; then
            continue
        fi

        write_status "requesting|10|Resolving video…"

        # Resolve video ID from the URL or search query
        yt-dlp "${YTDL_OPTS[@]}" --default-search ytsearch \
            --print id \
            --no-warnings \
            "$url" > "$RESOLVE_STDOUT" 2> "$RESOLVE_STDERR"
        resolve_exit=$?
        video_id=$(tail -n 1 "$RESOLVE_STDOUT" 2>/dev/null | tr -d '\r')

        if [ $resolve_exit -ne 0 ] || [ -z "$video_id" ]; then
            log_resolve_failure "$url" "$resolve_exit"
            error_line=$(grep -v '^[[:space:]]*$' "$RESOLVE_STDERR" 2>/dev/null | tail -n 1 | tr -d '\r')
            error_line="${error_line//|/-}"
            error_line="${error_line:0:180}"
            if [ -n "$error_line" ]; then
                write_status "error|0|Could not resolve video: $error_line"
            else
                write_status "error|0|Could not resolve video (yt-dlp exit $resolve_exit)"
            fi
            sleep 2
            write_status "idle|0|"
            continue
        fi

        # Check if already downloaded
        existing_file=$(ls "$YTDL_DIR/${video_id}".{mp4,mkv,webm,avi} 2>/dev/null | head -1)
        loudness_cache=""
        if [ -n "$existing_file" ] && [ -f "$existing_file" ]; then
            # Verify the video codec is H.264 (M2 has no hardware AV1/VP9 decoder)
            codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$existing_file" 2>/dev/null)
            if [ "$codec" != "h264" ]; then
                write_status "downloading|0|Slow codec ($codec), re-downloading…"
                rm -f "$existing_file" "${existing_file%.*}.loudness.json"
                existing_file=""
            else
                loudness_cache="${existing_file%.*}.loudness.json"
                if [ -f "$loudness_cache" ]; then
                    write_status "downloading|95|Launching from cache…"
                    sleep 1
                    write_status "playing|100|Playing on all monitors"
                    touch /tmp/polyptych-about-to-open
                    open_file "$existing_file"
                    sleep 2
                    write_status "idle|0|"
                    continue
                fi
            fi
        fi

        # If we don't have the file yet, download it
        if [ -z "$existing_file" ] || [ ! -f "$existing_file" ]; then
            write_status "downloading|0|Downloading… 0%"

            DL_EXIT=1
            for attempt in 1 2 3; do
                yt-dlp "${YTDL_OPTS[@]}" --default-search ytsearch \
                    --format "bestvideo[height<=1080][vcodec^=avc1]+bestaudio[ext=m4a]/best[height<=1080]" \
                    --merge-output-format mp4 \
                    --output "$YTDL_DIR/%(id)s.%(ext)s" \
                    --print after_move:"$YTDL_DIR/%(id)s.%(ext)s" \
                    --progress --newline \
                    "$url" > /tmp/polyptych-yt-dl-stdout.txt 2>/tmp/polyptych-yt-dl-stderr.txt &
                DL_PID=$!

                last_pct=""
                while kill -0 $DL_PID 2>/dev/null; do
                    if [ -f /tmp/polyptych-yt-dl-stderr.txt ]; then
                        pct=$(sed -n 's/^\[download\] *\([0-9.]*\)%.*/\1/p' /tmp/polyptych-yt-dl-stdout.txt | tail -1)
                        if [ -n "$pct" ] && [ "$pct" != "$last_pct" ]; then
                            last_pct="$pct"
                            int_pct=$(printf "%.0f" "$pct" 2>/dev/null || echo "$pct")
                            [ "$int_pct" -gt 0 ] 2>/dev/null && {
                                mapped=$((5 + int_pct * 75 / 100))
                                write_status "downloading|${mapped}|Downloading… ${int_pct}%"
                            }
                        fi
                    fi
                    sleep 0.5
                done

                wait $DL_PID
                DL_EXIT=$?
                if [ $DL_EXIT -eq 0 ]; then
                    break
                fi

                echo "$(date) attempt $attempt failed (exit=$DL_EXIT), $([ $attempt -lt 3 ] && echo "retrying..." || echo "giving up")" >> /tmp/polyptych-watcher-debug.log
                [ $attempt -eq 1 ] && sleep 5
                [ $attempt -eq 2 ] && sleep 15
            done

            if [ $DL_EXIT -ne 0 ]; then
                write_status "error|0|Download failed"
                sleep 2
                write_status "idle|0|"
                continue
            fi

            dl_path=$(cat /tmp/polyptych-yt-dl-stdout.txt 2>/dev/null | grep "^$YTDL_DIR/" | tail -1)
            if [ -z "$dl_path" ] || [ ! -f "$dl_path" ]; then
                dl_path=$(ls "$YTDL_DIR/${video_id}".* 2>/dev/null | head -1)
            fi

            if [ -z "$dl_path" ] || [ ! -f "$dl_path" ]; then
                write_status "error|0|Downloaded file not found"
                sleep 2
                write_status "idle|0|"
                continue
            fi
        else
            dl_path="$existing_file"
        fi

        # Measure loudness for two-pass EBU R128 normalization (matches YouTube)
        loudness_cache="${dl_path%.*}.loudness.json"
        if [ ! -f "$loudness_cache" ]; then
            write_status "downloading|80|Measuring loudness…"
            measure_loudness "$dl_path" > "$loudness_cache" 2>/dev/null &
            MEASURE_PID=$!
            mpct=80
            while kill -0 $MEASURE_PID 2>/dev/null; do
                [ "$mpct" -lt 94 ] && mpct=$((mpct + 1))
                write_status "downloading|${mpct}|Measuring loudness…"
                sleep 1
            done
            wait $MEASURE_PID 2>/dev/null || true
            write_status "downloading|95|Processing…"
        fi

        write_status "downloading|97|Launching polyptych…"
        sleep 1
        write_status "playing|100|Playing on all monitors"
        touch /tmp/polyptych-about-to-open
        open_file "$dl_path"
        sleep 2
        write_status "idle|0|"
    fi
    sleep 0.5
done
