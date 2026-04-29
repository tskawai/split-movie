#!/bin/bash
#
# split-movie.sh — 動画・音声ファイルをサイズ目安でセグメント分割する。
# 主な仕様: ffprobe で format ビットレートを取得し、ffmpeg segment（-c copy）で分割。
#   各パーツが MAX_MB を超える場合のみ再エンコード（映像あり: libx264+aac、映像なし: aac のみ）。
# 制限事項: format.bit_rate が無い／0 のコンテナではセグメント長が不正になる場合がある。
#   stat -c%s は GNU coreutils 前提。xargs 経由の引数は空白を含むと避けることを推奨。

# =========================
# 設定
# =========================
MAX_MB=200
# セグメント長計算での余裕係数（分子/分母）。約 0.95。bc に依存しないよう整数で指定。
SAFETY_NUM=95
SAFETY_DEN=100
PARALLEL=4   # 並列数
OUTPUT_PREFIX="output"

# xargs が起動するサブシェルでも関数内で参照できるよう export（未 export だと空になり glob が壊れる）
export MAX_MB SAFETY_NUM SAFETY_DEN OUTPUT_PREFIX

# =========================
# 1ファイル処理関数
# =========================
process_file() {
  INPUT="$1"

  echo "========================="
  echo "Processing: $INPUT"

  # ビットレート取得
  BITRATE=$(ffprobe -v error -show_entries format=bit_rate -of csv=p=0 "$INPUT")

  if [ -z "$BITRATE" ]; then
    echo "ビットレート取得失敗: $INPUT"
    return
  fi

  if ! [[ "$BITRATE" =~ ^[0-9]+$ ]] || [ "$BITRATE" -eq 0 ]; then
    echo "ビットレートが無効（0または数値ではない）: Bitrate=${BITRATE} 入力=${INPUT}"
    return
  fi

  # 分割時間計算（bc 不要・bash 整数のみ）
  _targetBits=$(( MAX_MB * 1024 * 1024 * 8 * SAFETY_NUM / SAFETY_DEN ))
  SEGMENT_TIME=$(( _targetBits / BITRATE ))

  if [ "$SEGMENT_TIME" -le 0 ]; then
    echo "セグメント時間不正: $INPUT"
    return
  fi

  EXT="${INPUT##*.}"
  BASENAME=$(basename "$INPUT" ".$EXT")

  echo "Bitrate: $BITRATE"
  echo "Segment time: $SEGMENT_TIME sec"

  # 分割実行
  ffmpeg -i "$INPUT" \
    -c copy \
    -map 0 \
    -f segment \
    -segment_time "$SEGMENT_TIME" \
    -reset_timestamps 1 \
    "${BASENAME}_${OUTPUT_PREFIX}_%03d.${EXT}"

  # =========================
  # サイズチェック & 修正
  # =========================
  for FILE in ${BASENAME}_${OUTPUT_PREFIX}_*.${EXT}; do
    SIZE_BYTES=$(stat -c%s "$FILE")
    SIZE_MB=$(( SIZE_BYTES / 1024 / 1024 ))

    if [ "$SIZE_MB" -gt "$MAX_MB" ]; then
      echo "再エンコード修正: $FILE (${SIZE_MB}MB)"

      TMP_FILE="${FILE}.tmp.${EXT}"

      _videoStreamIndex=$(ffprobe -v error -select_streams v:0 -show_entries stream=index -of csv=p=0 "$FILE" 2>/dev/null)

      if [ -n "$_videoStreamIndex" ]; then
        # 映像あり: サイズ制限付き H.264 + AAC
        if ! ffmpeg -y -i "$FILE" \
          -fs "${MAX_MB}M" \
          -c:v libx264 -preset veryfast -crf 23 \
          -c:a aac -b:a 128k \
          "$TMP_FILE"; then
          echo "再エンコード失敗: process_file 引数1=$INPUT 対象=$FILE (映像あり)"
          rm -f "$TMP_FILE"
          continue
        fi
      else
        # 音声のみ: 映像コーデックを付けない（libx264 を指定すると失敗するため）
        if ! ffmpeg -y -i "$FILE" \
          -fs "${MAX_MB}M" \
          -map 0:a \
          -c:a aac -b:a 128k \
          "$TMP_FILE"; then
          echo "再エンコード失敗: process_file 引数1=$INPUT 対象=$FILE (音声のみ)"
          rm -f "$TMP_FILE"
          continue
        fi
      fi

      mv "$TMP_FILE" "$FILE"
    fi
  done

  echo "完了: $INPUT"
}

export -f process_file

# =========================
# 入力チェック
# =========================
if [ "$#" -eq 0 ]; then
  echo "Usage:"
  echo "  $0 file.mp4"
  echo "  $0 *.mp4"
  exit 1
fi

# =========================
# 並列処理
# =========================
printf "%s\n" "$@" | xargs -P "$PARALLEL" -I {} bash -c 'process_file "$@"' _ {}

echo "========================="
echo "すべて完了"
