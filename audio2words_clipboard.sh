#!/bin/bash
# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Audio2Words (Transcribe → Obsidian)
# @raycast.mode fullOutput
#
# Optional parameters:
# @raycast.icon 🎙️

# 脚本目标：
# 1) 从剪贴板识别输入源（网络链接或本地音/视频路径）
# 2) 获取音频并压缩到适合转写的格式
# 3) 调用 OpenAI 转写接口生成逐字稿
# 4) 将逐字稿写入 Obsidian

set -euo pipefail

########################################
# 0. 加载独立 env 文件
########################################
ENV_FILE="$HOME/.env.video2note"
if [ -f "$ENV_FILE" ]; then
  set -a
  source "$ENV_FILE"
  set +a
fi

: "${OPENAI_API_KEY:?未设置 OPENAI_API_KEY}"
: "${OBSIDIAN_API_KEY:?未设置 OBSIDIAN_API_KEY}"

########################################
# 1. 从剪贴板识别输入源（网络链接 / 本地音视频路径）
########################################
CLIPBOARD_CONTENT="$(pbpaste)"
CLIPBOARD_NORMALIZED="$(echo "$CLIPBOARD_CONTENT" | tr '\r' '\n')"

SOURCE_KIND=""
MEDIA_URL=""
LOCAL_MEDIA_PATH=""
SOURCE_REF=""

MEDIA_URL="$(echo "$CLIPBOARD_NORMALIZED" \
  | grep -Eo 'https?://[^[:space:]]+' \
  | head -n1 || true)"

if [ -n "$MEDIA_URL" ]; then
  SOURCE_KIND="remote"
  SOURCE_REF="$MEDIA_URL"
fi

if [ -z "$SOURCE_KIND" ]; then
  FILE_URL="$(echo "$CLIPBOARD_NORMALIZED" \
    | grep -Eo 'file://[^[:space:]]+' \
    | head -n1 || true)"

  if [ -n "$FILE_URL" ]; then
    LOCAL_MEDIA_PATH="${FILE_URL#file://}"
    if [[ "$LOCAL_MEDIA_PATH" == localhost/* ]]; then
      LOCAL_MEDIA_PATH="/${LOCAL_MEDIA_PATH#localhost/}"
    fi
    LOCAL_MEDIA_PATH="${LOCAL_MEDIA_PATH//+/ }"
    LOCAL_MEDIA_PATH="$(printf '%b' "${LOCAL_MEDIA_PATH//%/\\x}")"
  else
    LOCAL_MEDIA_PATH="$(echo "$CLIPBOARD_NORMALIZED" \
      | sed -n '/[^[:space:]]/ { s/^[[:space:]]*//; s/[[:space:]]*$//; p; q; }')"
  fi

  if [[ "$LOCAL_MEDIA_PATH" == \"*\" ]]; then
    LOCAL_MEDIA_PATH="${LOCAL_MEDIA_PATH#\"}"
    LOCAL_MEDIA_PATH="${LOCAL_MEDIA_PATH%\"}"
  fi
  if [[ "$LOCAL_MEDIA_PATH" == \'*\' ]]; then
    LOCAL_MEDIA_PATH="${LOCAL_MEDIA_PATH#\'}"
    LOCAL_MEDIA_PATH="${LOCAL_MEDIA_PATH%\'}"
  fi
  if [[ "$LOCAL_MEDIA_PATH" == "~/"* ]]; then
    LOCAL_MEDIA_PATH="$HOME/${LOCAL_MEDIA_PATH#~/}"
  fi

  if [ -n "$LOCAL_MEDIA_PATH" ] && [ -f "$LOCAL_MEDIA_PATH" ]; then
    SOURCE_KIND="local"
    SOURCE_REF="file://${LOCAL_MEDIA_PATH}"
  fi
fi

if [ -z "$SOURCE_KIND" ]; then
  echo "## ❌ 未识别到可用输入（网络链接或本地音视频路径）"
  echo
  echo "剪贴板内容："
  echo '```'
  echo "$CLIPBOARD_CONTENT"
  echo '```'
  exit 1
fi

echo "## 🎙️ 音视频转写到 Obsidian"
echo
if [ "$SOURCE_KIND" = "remote" ]; then
  echo "- 网络链接：\`$MEDIA_URL\`"
else
  echo "- 本地文件：\`$LOCAL_MEDIA_PATH\`"
fi
echo

########################################
# 2. 基础配置
########################################
WORKDIR="$HOME/Video2Note/work"
OBSIDIAN_BASE_URL="https://127.0.0.1:27124"
RUN_TS="$(date +"%y%m%d%H%M%S")"

mkdir -p "$WORKDIR"

########################################
# 3. 获取标题
########################################
echo "### 0) 获取标题..."
if [ "$SOURCE_KIND" = "remote" ]; then
  MEDIA_TITLE="$(yt-dlp --print title "$MEDIA_URL" | head -n1 || true)"
else
  MEDIA_TITLE="$(basename "$LOCAL_MEDIA_PATH")"
  MEDIA_TITLE="${MEDIA_TITLE%.*}"
fi
MEDIA_TITLE="${MEDIA_TITLE:-未命名音视频}"
echo "标题：$MEDIA_TITLE"
echo

RUN_TITLE_SAFE="$(echo "$MEDIA_TITLE" \
  | tr '\r\n' '  ' \
  | sed -E 's/[\/:]/_/g; s/[[:space:]]+/_/g; s/^_+//; s/_+$//')"
RUN_TITLE_SAFE="${RUN_TITLE_SAFE:-untitled}"

RUN_DIR="$WORKDIR/${RUN_TS}_${RUN_TITLE_SAFE}"
RAW_AUDIO_FILE="${RUN_TS}.mp3"
COMPRESSED_AUDIO="${RUN_TS}.compressed.mp3"
OBSIDIAN_OUT_FILE="${RUN_TS}.obsidian.out.txt"
# 设置转写接口上传文件大小上限，略低于 25 MB，给 multipart 请求留出余量。
MAX_TRANSCRIBE_BYTES=24900000
# 设置每个音频分段的最大时长，避免单次转写请求处理过长音频。
MAX_SEGMENT_SECONDS=1200

mkdir -p "$RUN_DIR"
cd "$RUN_DIR"

echo "中间文件目录：$RUN_DIR"
echo

########################################
# 4. 获取音频
########################################
if [ "$SOURCE_KIND" = "remote" ]; then
  echo "### 1) 下载音频（yt-dlp → mp3）..."
  AUDIO_FILE="$RAW_AUDIO_FILE"
  yt-dlp -x --audio-format mp3 --audio-quality 0 \
    -o "${RUN_TS}.%(ext)s" "$MEDIA_URL"
else
  echo "### 1) 提取本地音频（ffmpeg → mp3）..."
  AUDIO_FILE="$RAW_AUDIO_FILE"
  ffmpeg -y -i "$LOCAL_MEDIA_PATH" -vn -c:a libmp3lame -q:a 0 "$AUDIO_FILE"
fi

[ -f "$AUDIO_FILE" ] || { echo "❌ 未找到音频文件"; exit 1; }

echo "音频文件：$AUDIO_FILE"
echo

########################################
# 5. 压缩音频
########################################
echo "### 1.1) 压缩音频（mp3 / mono / 自适应码率）..."
COMPRESSED_AUDIO_SIZE_BYTES=""
COMPRESSED_AUDIO_BITRATE=""

for BITRATE in 48k 32k 24k 16k; do
  echo "尝试压缩码率：$BITRATE"
  ffmpeg -y -i "$AUDIO_FILE" -vn -map_metadata -1 -id3v2_version 3 \
    -ac 1 -ar 16000 -b:a "$BITRATE" -c:a libmp3lame "$COMPRESSED_AUDIO"

  [ -f "$COMPRESSED_AUDIO" ] || { echo "❌ 音频压缩失败"; exit 1; }

  COMPRESSED_AUDIO_SIZE_BYTES="$(wc -c < "$COMPRESSED_AUDIO" | tr -d '[:space:]')"
  if [ "$COMPRESSED_AUDIO_SIZE_BYTES" -lt "$MAX_TRANSCRIBE_BYTES" ]; then
    COMPRESSED_AUDIO_BITRATE="$BITRATE"
    break
  fi
done

if [ -z "$COMPRESSED_AUDIO_BITRATE" ]; then
  echo "❌ 压缩后音频仍超过转写接口大小限制"
  echo "音频文件：$RUN_DIR/$COMPRESSED_AUDIO"
  echo "音频大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"
  echo "当前 OpenAI 转写接口要求上传文件小于 25 MB。"
  exit 1
fi

echo "压缩完成：$COMPRESSED_AUDIO"
echo "压缩码率：$COMPRESSED_AUDIO_BITRATE"
echo "压缩后大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"
echo

########################################
# 6. 读取音频时长
########################################
echo "### 1.2) 检查音频时长..."
# 使用 ffprobe 读取压缩音频的总时长；读取失败时先返回空值，由后续校验统一处理。
AUDIO_DURATION_RAW="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$COMPRESSED_AUDIO" || true)"
# 把可能带小数的时长四舍五入为整数秒；解析失败时使用 0 作为兜底值。
AUDIO_DURATION_SECONDS="$(printf '%.0f' "${AUDIO_DURATION_RAW:-0}" 2>/dev/null || echo 0)"

# 时长小于等于 0 表示 ffprobe 未能正确识别音频，继续处理会导致分段逻辑失效。
if [ "$AUDIO_DURATION_SECONDS" -le 0 ]; then
  echo "❌ 无法读取音频时长"
  exit 1
fi

echo "音频时长：${AUDIO_DURATION_SECONDS} 秒"
echo

########################################
# 7. 切分音频
########################################
echo "### 1.3) 切分音频..."
# 为本次运行创建独立分段目录，避免不同任务生成的分段文件互相覆盖。
SEGMENT_DIR="$RUN_DIR/segments"
mkdir -p "$SEGMENT_DIR"
# 初始化分段文件数组，后续转写循环会严格按照文件名顺序处理这些文件。
SEGMENT_FILES=()

# 短音频也复制成统一的 segment_000.mp3，避免后续维护两套转写流程。
if [ "$AUDIO_DURATION_SECONDS" -le "$MAX_SEGMENT_SECONDS" ]; then
  echo "音频时长未超过 ${MAX_SEGMENT_SECONDS} 秒，无需切分"
  cp "$COMPRESSED_AUDIO" "$SEGMENT_DIR/segment_000.mp3"
else
  echo "音频超过 ${MAX_SEGMENT_SECONDS} 秒，开始切分"
  # 压缩阶段已经完成编码，这里直接复制音频流，减少再次编码造成的耗时和音质损失。
  ffmpeg -y -i "$COMPRESSED_AUDIO" -f segment -segment_time "$MAX_SEGMENT_SECONDS" -c copy "$SEGMENT_DIR/segment_%03d.mp3"
fi

# 使用 NUL 分隔读取文件名，确保目录名或文件名包含空格时仍能正确处理。
while IFS= read -r -d '' file; do
  SEGMENT_FILES+=("$file")
# 文件名包含三位序号，排序后即可保证逐字稿按原音频时间顺序拼接。
done < <(find "$SEGMENT_DIR" -maxdepth 1 -type f -name 'segment_*.mp3' -print0 | sort -z)

# 没有分段文件说明复制或 ffmpeg 切分失败，不能继续调用转写接口。
if [ "${#SEGMENT_FILES[@]}" -eq 0 ]; then
  echo "❌ 切分失败，未生成任何分段文件"
  exit 1
fi

echo "切分完成，共 ${#SEGMENT_FILES[@]} 段"
# 输出每个分段的实际时长，方便从 Raycast 日志判断切分结果是否符合预期。
for SEG in "${SEGMENT_FILES[@]}"; do
  SEG_DURATION_RAW="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$SEG" || true)"
  SEG_DURATION_SECONDS="$(printf '%.0f' "${SEG_DURATION_RAW:-0}" 2>/dev/null || echo 0)"
  echo "- $(basename "$SEG") : ${SEG_DURATION_SECONDS} 秒"
done
echo

########################################
# 8. 分段转写并拼接逐字稿
########################################
echo "### 2) 转写（分段）..."
# 完整逐字稿从空字符串开始，每个分段成功后按原始顺序追加。
ALL_TEXT=""
# 当前分段序号用于输出直观的转写进度。
SEGMENT_INDEX=0
TOTAL_SEGMENTS="${#SEGMENT_FILES[@]}"

for SEG in "${SEGMENT_FILES[@]}"; do
  SEGMENT_INDEX=$((SEGMENT_INDEX + 1))
  SEGMENT_BASENAME="$(basename "$SEG")"
  # 每个分段使用独立的响应文件和错误日志，失败时可以准确定位具体分段。
  SEGMENT_OUT_FILE="$RUN_DIR/${SEGMENT_BASENAME}.transcribe.json"
  SEGMENT_ERR_FILE="$RUN_DIR/${SEGMENT_BASENAME}.transcribe.err.txt"

  echo "[$SEGMENT_INDEX/$TOTAL_SEGMENTS] 正在转写：$SEGMENT_BASENAME"

  TRANSCRIBE_CURL_EXIT_CODE=0
  # 逐段调用 OpenAI 音频转写接口，响应体写入文件，同时单独记录 HTTP 状态码。
  TRANSCRIBE_HTTP_CODE="$(curl -sS --http1.1 --connect-timeout 20 --max-time 300 \
    --retry 3 --retry-delay 2 --retry-all-errors \
    -w "%{http_code}" -o "$SEGMENT_OUT_FILE" \
    -X POST "https://api.openai.com/v1/audio/transcriptions" \
    -H "Authorization: Bearer $OPENAI_API_KEY" \
    -F "file=@${SEG};type=audio/mpeg" \
    -F "model=gpt-4o-transcribe" \
    -F "chunking_strategy=auto" \
    -F "response_format=json" \
    2> "$SEGMENT_ERR_FILE")" || TRANSCRIBE_CURL_EXIT_CODE=$?

  # curl 非 0 表示请求尚未获得有效 HTTP 响应，例如网络中断、超时或 TLS 错误。
  if [ "$TRANSCRIBE_CURL_EXIT_CODE" -ne 0 ]; then
    echo "❌ 转写调用失败（网络或 TLS 错误）：$SEGMENT_BASENAME"
    echo "curl 退出码：$TRANSCRIBE_CURL_EXIT_CODE"
    echo "错误日志：$SEGMENT_ERR_FILE"
    if [ -s "$SEGMENT_ERR_FILE" ]; then
      cat "$SEGMENT_ERR_FILE"
    fi
    exit 1
  fi

  # 网络请求成功后删除不再需要的 curl 错误日志。
  rm -f "$SEGMENT_ERR_FILE"

  # HTTP 状态码不是 200 时，从响应 JSON 中提取更明确的 API 错误信息。
  if [ "$TRANSCRIBE_HTTP_CODE" != "200" ]; then
    SEGMENT_ERROR_CODE="$(jq -r '.error.code // empty' "$SEGMENT_OUT_FILE" 2>/dev/null || true)"
    SEGMENT_ERROR_MSG="$(jq -r '.error.message // empty' "$SEGMENT_OUT_FILE" 2>/dev/null || true)"

    echo "❌ 转写调用失败（HTTP $TRANSCRIBE_HTTP_CODE）：$SEGMENT_BASENAME"
    if [ "$TRANSCRIBE_HTTP_CODE" = "401" ] && [ "$SEGMENT_ERROR_CODE" = "account_deactivated" ]; then
      echo "检测到 OpenAI 账号已停用（account_deactivated）。"
      echo "请登录 OpenAI 控制台检查账号状态，并在 $HOME/.env.video2note 中更新可用的 OPENAI_API_KEY。"
    fi

    if [ -n "$SEGMENT_ERROR_MSG" ]; then
      echo "$SEGMENT_ERROR_MSG"
    else
      cat "$SEGMENT_OUT_FILE"
    fi
    exit 1
  fi

  # 成功响应必须是合法 JSON，否则无法可靠提取 text 字段。
  if ! jq -e . "$SEGMENT_OUT_FILE" >/dev/null 2>&1; then
    echo "❌ 转写返回内容不是合法 JSON：$SEGMENT_BASENAME"
    echo "响应文件：$SEGMENT_OUT_FILE"
    cat "$SEGMENT_OUT_FILE"
    exit 1
  fi

  # 提取当前分段逐字稿，并拒绝空文本，避免静默生成内容不完整的 Obsidian 笔记。
  TEXT_PART="$(jq -r '.text // empty' "$SEGMENT_OUT_FILE")"
  if [ -z "$TEXT_PART" ]; then
    echo "❌ 转写返回为空：$SEGMENT_BASENAME"
    exit 1
  fi

  # 第一段直接赋值，后续分段用一个空行分隔，保持逐字稿可读性。
  if [ -z "$ALL_TEXT" ]; then
    ALL_TEXT="$TEXT_PART"
  else
    ALL_TEXT="${ALL_TEXT}"$'\n\n'"$TEXT_PART"
  fi

  # 当前分段内容已经进入内存，删除响应文件以减少工作目录中的临时文件。
  rm -f "$SEGMENT_OUT_FILE"
done

# 所有分段成功后才生成最终逐字稿；任何分段失败都会在前面的循环中立即退出。
TEXT="$ALL_TEXT"
[ -n "$TEXT" ] || { echo "❌ 全部分段转写后结果为空"; exit 1; }

echo "全部转写完成，文本长度：${#TEXT}"
echo

########################################
# 9. 保存逐字稿
########################################
TXT_FILENAME="${RUN_TS}.txt"
echo "$TEXT" > "$TXT_FILENAME"

echo "逐字稿已保存：$RUN_DIR/$TXT_FILENAME"
echo

########################################
# 10. 组装 Obsidian 笔记
########################################
TIMESTAMP_HUMAN="$(date +"%Y-%m-%d %H:%M:%S")"
TS_NOTE="$(date +"%y%m%d%H%M%S")"
NOTE_PATH="${TS_NOTE}.md"

NOTE_CONTENT=$(cat <<EOF
---
created: "$TIMESTAMP_HUMAN"
source: $SOURCE_REF
---
#review #flashcards

## 逐字稿

~~~text
$TEXT

上面是一个视频的逐字稿,可能有识别不准的字,帮我总结其内容,用markdown格式,标题最高使用二级标题（##），二级标题可出现多次.回复内容中不需要再赘述格式要求. 
~~~
EOF
)

########################################
# 11. 写入 Obsidian
########################################
echo "### 3) 写入 Obsidian..."

OBSIDIAN_HTTP_CODE="$(echo "$NOTE_CONTENT" | curl -s -k \
  -w "%{http_code}" -o "$OBSIDIAN_OUT_FILE" \
  -X PUT "${OBSIDIAN_BASE_URL}/vault/${NOTE_PATH}" \
  -H "Authorization: Bearer ${OBSIDIAN_API_KEY}" \
  -H "Content-Type: text/markdown; charset=utf-8" \
  --data-binary @-)"

if [[ "$OBSIDIAN_HTTP_CODE" != "200" && "$OBSIDIAN_HTTP_CODE" != "204" ]]; then
  echo "❌ Obsidian 写入失败"
  cat "$OBSIDIAN_OUT_FILE"
  exit 1
fi

rm -f "$OBSIDIAN_OUT_FILE"

########################################
# 12. 成功提示
########################################
echo
echo "### ✅ 完成"
echo "- 笔记路径（Vault 根目录）：\`$NOTE_PATH\`"
echo "- 本地中间文件目录：\`$RUN_DIR\`"
echo "- 本地逐字稿：\`$RUN_DIR/$TXT_FILENAME\`"
echo "- 分段目录：\`$SEGMENT_DIR\`"
