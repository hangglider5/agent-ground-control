#!/bin/bash

set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

VIDEO_ROOT="${AGC_VIDEO_ROOT:-artifacts/video}"
OUTPUT="${1:-$VIDEO_ROOT/agent-ground-control-demo-captioned-v7.mp4}"
[ ! -e "$OUTPUT" ] || {
  echo "refusing to overwrite: $OUTPUT" >&2
  exit 65
}
mkdir -p "$(dirname "$OUTPUT")"

ffmpeg -hide_banner -y \
  -loop 1 -framerate 30 -t 13.30 -i assets/submission/recording-backdrop.png \
  -i "$VIDEO_ROOT/captures/01-menu-popover.mov" \
  -i "$VIDEO_ROOT/captures/02-demo-lab-v2.mov" \
  -i "$VIDEO_ROOT/captures/03-orphan-inspector.mov" \
  -i "$VIDEO_ROOT/captures/05-dirty-worktree.mov" \
  -loop 1 -framerate 30 -t 4.60 -i "$VIDEO_ROOT/review/cli-evidence/dirty-blocked.png" \
  -i "$VIDEO_ROOT/captures/05-adapter-timeout.mov" \
  -loop 1 -framerate 30 -t 10.10 -i "$VIDEO_ROOT/review/cli-evidence/cli-plan.png" \
  -loop 1 -framerate 30 -t 18.60 -i "$VIDEO_ROOT/review/cli-evidence/cli-confirm.png" \
  -i "$VIDEO_ROOT/captures/07-post-state-receipt.mov" \
  -loop 1 -framerate 30 -t 22.60 -i assets/design/agent-ground-control/architecture-en-video.png \
  -loop 1 -framerate 30 -t 17.50 -i assets/submission/video-codex-build.png \
  -loop 1 -framerate 30 -t 9.10 -i assets/submission/video-end-card.png \
  -i "$VIDEO_ROOT/agent-ground-control-voiceover-master-normalized.wav" \
  -filter_complex "
    [8:v]split=2[confirm_action][confirm_reuse];
    [0:v]fps=30,trim=end_frame=398,setpts=PTS-STARTPTS,scale=1600:900:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v0];
    [1:v]fps=30,trim=start=0.30:end=17.90,setpts=PTS-STARTPTS,trim=end_frame=528,setpts=PTS-STARTPTS,scale=-2:860,pad=1920:1080:(ow-iw)/2:20:color=0x070b13[v1];
    [2:v]fps=30,trim=start=0.20:end=13.8334,setpts=PTS-STARTPTS,trim=end_frame=409,setpts=PTS-STARTPTS,scale=-2:860,pad=1920:1080:(ow-iw)/2:20:color=0x070b13[v2];
    [3:v]fps=30,trim=start=0:end=12.00,setpts=PTS-STARTPTS,tpad=stop_mode=clone:stop_duration=12.00,trim=end_frame=362,setpts=PTS-STARTPTS,scale=-2:860,pad=1920:1080:(ow-iw)/2:20:color=0x070b13[v3];
    [4:v]fps=30,trim=start=0.30,setpts=PTS-STARTPTS,trim=end_frame=85,setpts=PTS-STARTPTS,scale=-2:860,pad=1920:1080:(ow-iw)/2:20:color=0x070b13[v4];
    [5:v]fps=30,trim=end_frame=135,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v5];
    [6:v]fps=30,trim=start=0.30,setpts=PTS-STARTPTS,tpad=stop_mode=clone:stop_duration=12.00,trim=end_frame=130,setpts=PTS-STARTPTS,scale=-2:860,pad=1920:1080:(ow-iw)/2:20:color=0x070b13[v6];
    [7:v]fps=30,trim=end_frame=299,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v7];
    [confirm_action]fps=30,trim=end_frame=366,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v8];
    [9:v]fps=30,trim=start=0.30,setpts=PTS-STARTPTS,trim=end_frame=285,setpts=PTS-STARTPTS,scale=-2:860,pad=1920:1080:(ow-iw)/2:20:color=0x070b13[v9];
    [confirm_reuse]fps=30,trim=end_frame=188,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v10];
    [10:v]fps=30,trim=end_frame=678,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v11];
    [11:v]fps=30,trim=end_frame=523,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v12];
    [12:v]fps=30,trim=end_frame=270,setpts=PTS-STARTPTS,scale=1600:900,pad=1920:1080:(ow-iw)/2:0:color=0x070b13[v13];
    [v0][v1][v2][v3][v4][v5][v6][v7][v8][v9][v10][v11][v12][v13]concat=n=14:v=1:a=0[assembled];
    [assembled]subtitles=$VIDEO_ROOT/agent-ground-control-en.srt:force_style='FontName=Helvetica Neue,FontSize=18,PrimaryColour=&H00FFFFFF,OutlineColour=&H00000000,BorderStyle=1,Outline=1,Shadow=0,Alignment=2,MarginV=22'[video]
  " \
  -map "[video]" -map 13:a:0 \
  -c:v libx264 -preset medium -crf 18 -pix_fmt yuv420p -r 30 \
  -c:a aac -b:a 192k -ar 48000 -ac 2 \
  -frames:v 4656 -movflags +faststart "$OUTPUT"

chmod 0600 "$OUTPUT"
ffprobe -v error \
  -show_entries stream=codec_name,width,height,r_frame_rate,sample_rate,channels \
  -show_entries format=duration,size \
  -of json "$OUTPUT"
