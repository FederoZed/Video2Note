#!/bin/bash
# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Video2Obsidian (Whisper → Obsidian)
# @raycast.mode fullOutput
#
# Optional parameters:
# @raycast.icon 🎧

# 脚本目标：
# 1) 从剪贴板识别输入源（网络链接或本地视频路径）
# 2) 下载音频并压缩到更适合转写的格式
# 3) 自动切分长音频，逐段调用 OpenAI Whisper 生成逐字稿
# 4) 调用 Chat Completions 生成结构化总结
# 5) 通过 Obsidian Local REST API 写入笔记

# 安全模式：
# -e: 任一命令失败立即退出
# -u: 使用未定义变量时报错
# -o pipefail: 管道中任一子命令失败即视为失败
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
# 1. 从剪贴板识别输入源（网络链接 / 本地视频路径）
########################################
CLIPBOARD_CONTENT="$(pbpaste)"
CLIPBOARD_NORMALIZED="$(echo "$CLIPBOARD_CONTENT" | tr '\r' '\n')"

SOURCE_KIND=""
VIDEO_URL=""
LOCAL_VIDEO_PATH=""
SOURCE_REF=""

VIDEO_URL="$(echo "$CLIPBOARD_NORMALIZED" \
  | grep -Eo 'https?://[^[:space:]]+' \
  | head -n1 || true)"

if [ -n "$VIDEO_URL" ]; then
  SOURCE_KIND="remote"
  SOURCE_REF="$VIDEO_URL"
fi

if [ -z "$SOURCE_KIND" ]; then
  FILE_URL="$(echo "$CLIPBOARD_NORMALIZED" \
    | grep -Eo 'file://[^[:space:]]+' \
    | head -n1 || true)"

  if [ -n "$FILE_URL" ]; then
    LOCAL_VIDEO_PATH="${FILE_URL#file://}"
    if [[ "$LOCAL_VIDEO_PATH" == localhost/* ]]; then
      LOCAL_VIDEO_PATH="/${LOCAL_VIDEO_PATH#localhost/}"
    fi
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH//+/ }"
    LOCAL_VIDEO_PATH="$(printf '%b' "${LOCAL_VIDEO_PATH//%/\\x}")"
  else
    LOCAL_VIDEO_PATH="$(echo "$CLIPBOARD_NORMALIZED" \
      | sed -n '/[^[:space:]]/ { s/^[[:space:]]*//; s/[[:space:]]*$//; p; q; }')"
  fi

  if [[ "$LOCAL_VIDEO_PATH" == \"*\" ]]; then
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH#\"}"
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH%\"}"
  fi
  if [[ "$LOCAL_VIDEO_PATH" == \'*\' ]]; then
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH#\'}"
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH%\'}"
  fi
  if [[ "$LOCAL_VIDEO_PATH" == "~/"* ]]; then
    LOCAL_VIDEO_PATH="$HOME/${LOCAL_VIDEO_PATH#~/}"
  fi

  if [ -n "$LOCAL_VIDEO_PATH" ] && [ -f "$LOCAL_VIDEO_PATH" ]; then
    SOURCE_KIND="local"
    SOURCE_REF="file://${LOCAL_VIDEO_PATH}"
  fi
fi

if [ -z "$SOURCE_KIND" ]; then
  echo "## ❌ 未识别到可用输入（网络链接或本地视频路径）"
  echo
  echo "剪贴板内容："
  echo '```'
  echo "$CLIPBOARD_CONTENT"
  echo '```'
  exit 1
fi

echo "## 🎧 视频转录到 Obsidian"
echo
if [ "$SOURCE_KIND" = "remote" ]; then
  echo "- 网络链接：\`$VIDEO_URL\`"
else
  echo "- 本地视频：\`$LOCAL_VIDEO_PATH\`"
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
# 3. 获取视频标题
########################################
echo "### 0) 获取视频标题..."
if [ "$SOURCE_KIND" = "remote" ]; then
  VIDEO_TITLE="$(yt-dlp --print title "$VIDEO_URL" | head -n1 || true)"
else
  VIDEO_TITLE="$(basename "$LOCAL_VIDEO_PATH")"
  VIDEO_TITLE="${VIDEO_TITLE%.*}"
fi
VIDEO_TITLE="${VIDEO_TITLE:-未命名视频}"
echo "视频标题：$VIDEO_TITLE"
echo

RUN_TITLE_SAFE="$(echo "$VIDEO_TITLE" \
  | tr '\r\n' '  ' \
  | sed -E 's/[\/:]/_/g; s/[[:space:]]+/_/g; s/^_+//; s/_+$//')"
RUN_TITLE_SAFE="${RUN_TITLE_SAFE:-untitled}"

RUN_DIR="$WORKDIR/${RUN_TS}_${RUN_TITLE_SAFE}"
RAW_AUDIO_FILE="${RUN_TS}.mp3"
COMPRESSED_AUDIO="${RUN_TS}.compressed.mp3"
WHISPER_OUT_FILE="${RUN_TS}.whisper.out.txt"
WHISPER_CURL_ERR_FILE="${RUN_TS}.whisper.curl.err.txt"
CHAT_OUT_FILE="${RUN_TS}.chat.out.json"
CHAT_CURL_ERR_FILE="${RUN_TS}.chat.curl.err.txt"
OBSIDIAN_OUT_FILE="${RUN_TS}.obsidian.out.txt"
MAX_TRANSCRIBE_BYTES=24900000

# 单段最长控制在 1200 秒，低于 1400 秒限制，留出安全余量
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
    -o "${RUN_TS}.%(ext)s" "$VIDEO_URL"
else
  echo "### 1) 提取本地视频音频（ffmpeg → mp3）..."
  AUDIO_FILE="$RAW_AUDIO_FILE"
  ffmpeg -y -i "$LOCAL_VIDEO_PATH" -vn -c:a libmp3lame -q:a 0 "$AUDIO_FILE"
fi

if [ -z "$AUDIO_FILE" ]; then
  echo "❌ 未找到 mp3 文件"
  exit 1
fi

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
# 5.2 读取音频时长
########################################
echo "### 1.2) 检查音频时长..."
AUDIO_DURATION_RAW="$(ffprobe -v error -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$COMPRESSED_AUDIO" || true)"

AUDIO_DURATION_SECONDS="$(printf '%.0f' "${AUDIO_DURATION_RAW:-0}" 2>/dev/null || echo 0)"

if [ "$AUDIO_DURATION_SECONDS" -le 0 ]; then
  echo "❌ 无法读取音频时长"
  exit 1
fi

echo "音频时长：${AUDIO_DURATION_SECONDS} 秒"
echo

########################################
# 5.3 切分音频（避免超过模型单段时长限制）
########################################
echo "### 1.3) 切分音频..."

SEGMENT_DIR="$RUN_DIR/segments"
mkdir -p "$SEGMENT_DIR"

SEGMENT_FILES=()

if [ "$AUDIO_DURATION_SECONDS" -le "$MAX_SEGMENT_SECONDS" ]; then
  echo "音频时长未超过 ${MAX_SEGMENT_SECONDS} 秒，无需切分"
  cp "$COMPRESSED_AUDIO" "$SEGMENT_DIR/segment_000.mp3"
else
  echo "音频超过 ${MAX_SEGMENT_SECONDS} 秒，开始切分"
  ffmpeg -y -i "$COMPRESSED_AUDIO" \
    -f segment \
    -segment_time "$MAX_SEGMENT_SECONDS" \
    -c copy \
    "$SEGMENT_DIR/segment_%03d.mp3"
fi

while IFS= read -r -d '' file; do
  SEGMENT_FILES+=("$file")
done < <(find "$SEGMENT_DIR" -maxdepth 1 -type f -name 'segment_*.mp3' -print0 | sort -z)

if [ "${#SEGMENT_FILES[@]}" -eq 0 ]; then
  echo "❌ 切分失败，未生成任何分段文件"
  exit 1
fi

echo "切分完成，共 ${#SEGMENT_FILES[@]} 段"
for seg in "${SEGMENT_FILES[@]}"; do
  SEG_DUR_RAW="$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$seg" || true)"
  SEG_DUR_SEC="$(printf '%.0f' "${SEG_DUR_RAW:-0}" 2>/dev/null || echo 0)"
  echo "- $(basename "$seg") : ${SEG_DUR_SEC} 秒"
done
echo

########################################
# 6. 转写（多段）
########################################
echo "### 2) 转写（分段）..."

ALL_TEXT=""
SEG_INDEX=0
TOTAL_SEGMENTS="${#SEGMENT_FILES[@]}"

for SEG in "${SEGMENT_FILES[@]}"; do
  SEG_INDEX=$((SEG_INDEX + 1))
  SEG_BASENAME="$(basename "$SEG")"
  SEG_OUT_FILE="$RUN_DIR/${SEG_BASENAME}.whisper.json"
  SEG_ERR_FILE="$RUN_DIR/${SEG_BASENAME}.whisper.err.txt"

  echo "[$SEG_INDEX/$TOTAL_SEGMENTS] 正在转写：$SEG_BASENAME"

  WHISPER_CURL_EXIT_CODE=0
  WHISPER_HTTP_CODE="$(curl -sS --http1.1 --connect-timeout 20 --max-time 300 \
    --retry 3 --retry-delay 2 --retry-all-errors \
    -w "%{http_code}" -o "$SEG_OUT_FILE" \
    -X POST "https://api.openai.com/v1/audio/transcriptions" \
    -H "Authorization: Bearer $OPENAI_API_KEY" \
    -F "file=@${SEG};type=audio/mpeg" \
    -F "model=gpt-4o-transcribe" \
    -F "chunking_strategy=auto" \
    -F "response_format=json" \
    2> "$SEG_ERR_FILE")" || WHISPER_CURL_EXIT_CODE=$?

  if [ "$WHISPER_CURL_EXIT_CODE" -ne 0 ]; then
    echo "❌ Whisper 调用失败（网络或 TLS 错误）：$SEG_BASENAME"
    echo "curl 退出码：$WHISPER_CURL_EXIT_CODE"
    echo "错误日志：$SEG_ERR_FILE"
    if [ -s "$SEG_ERR_FILE" ]; then
      cat "$SEG_ERR_FILE"
    fi
    exit 1
  fi

  rm -f "$SEG_ERR_FILE"

  if [ "$WHISPER_HTTP_CODE" != "200" ]; then
    SEG_ERROR_CODE="$(jq -r '.error.code // empty' "$SEG_OUT_FILE" 2>/dev/null || true)"
    SEG_ERROR_MSG="$(jq -r '.error.message // empty' "$SEG_OUT_FILE" 2>/dev/null || true)"

    echo "❌ Whisper 调用失败（HTTP $WHISPER_HTTP_CODE）：$SEG_BASENAME"
    if [ "$WHISPER_HTTP_CODE" = "401" ] && [ "$SEG_ERROR_CODE" = "account_deactivated" ]; then
      echo "检测到 OpenAI 账号已停用（account_deactivated）。"
      echo "请检查 OPENAI_API_KEY。"
    fi

    if [ -n "$SEG_ERROR_MSG" ]; then
      echo "$SEG_ERROR_MSG"
    else
      cat "$SEG_OUT_FILE"
    fi
    exit 1
  fi

  if ! jq -e . "$SEG_OUT_FILE" >/dev/null 2>&1; then
    echo "❌ Whisper 返回内容不是合法 JSON：$SEG_BASENAME"
    cat "$SEG_OUT_FILE"
    exit 1
  fi

  TEXT_PART="$(jq -r '.text // empty' "$SEG_OUT_FILE")"

  if [ -z "$TEXT_PART" ]; then
    echo "❌ Whisper 返回为空：$SEG_BASENAME"
    exit 1
  fi

  if [ -z "$ALL_TEXT" ]; then
    ALL_TEXT="$TEXT_PART"
  else
    ALL_TEXT="${ALL_TEXT}"$'\n\n'"$TEXT_PART"
  fi

  rm -f "$SEG_OUT_FILE"
done

TEXT="$ALL_TEXT"

[ -n "$TEXT" ] || { echo "❌ 全部分段转写后结果为空"; exit 1; }

echo "全部转写完成，文本长度：${#TEXT}"
echo

########################################
# 7. 保存逐字稿
########################################
TXT_FILENAME="${RUN_TS}.txt"
echo "$TEXT" > "$TXT_FILENAME"

echo "逐字稿已保存：$RUN_DIR/$TXT_FILENAME"
echo

########################################
# 8. ChatGPT 总结（heredoc + jq 安全版）
########################################
echo "### 3) ChatGPT 总结..."

PROMPT=$(cat <<'EOF'
以下是一个音视频的逐字稿，可能有识别不准的字,请你以 Markdown 格式完成总结,标题最高使用二级标题（##），二级标题可出现多次；回复内容中不需要再赘述格式要求.
EOF
)

CHAT_JSON=$(jq -n \
  --arg prompt "$PROMPT" \
  --arg text "$TEXT" '
{
  model: "gpt-5.4",
  messages: [
    { "role": "system", "content": "你是一个专业的知识整理助手。" },
    { "role": "user", "content": ($prompt + "\n\n" + $text) }
  ]
}')

CHAT_CURL_EXIT_CODE=0
CHAT_HTTP_CODE="$(echo "$CHAT_JSON" | curl -sS --http1.1 --connect-timeout 20 --max-time 300 \
  --retry 3 --retry-delay 2 --retry-all-errors \
  -w "%{http_code}" -o "$CHAT_OUT_FILE" \
  https://api.openai.com/v1/chat/completions \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: application/json" \
  -d @- \
  2> "$CHAT_CURL_ERR_FILE")" || CHAT_CURL_EXIT_CODE=$?

if [ "$CHAT_CURL_EXIT_CODE" -ne 0 ]; then
  echo "❌ ChatGPT 总结调用失败（网络或连接错误）"
  echo "curl 退出码：$CHAT_CURL_EXIT_CODE"
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  echo "错误日志：$RUN_DIR/$CHAT_CURL_ERR_FILE"
  if [ -s "$CHAT_CURL_ERR_FILE" ]; then
    cat "$CHAT_CURL_ERR_FILE"
  fi
  if [ -s "$CHAT_OUT_FILE" ]; then
    echo "返回内容："
    cat "$CHAT_OUT_FILE"
  fi
  exit 1
fi

rm -f "$CHAT_CURL_ERR_FILE"

if [ "$CHAT_HTTP_CODE" = "000" ]; then
  echo "❌ ChatGPT 总结调用失败（HTTP 000，通常表示连接失败）"
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  if [ -s "$CHAT_OUT_FILE" ]; then
    echo "返回内容："
    cat "$CHAT_OUT_FILE"
  fi
  exit 1
fi

if [ "$CHAT_HTTP_CODE" != "200" ]; then
  CHAT_ERROR_CODE="$(jq -r '.error.code // empty' "$CHAT_OUT_FILE" 2>/dev/null || true)"
  CHAT_ERROR_MSG="$(jq -r '.error.message // empty' "$CHAT_OUT_FILE" 2>/dev/null || true)"

  echo "❌ ChatGPT 总结调用失败（HTTP $CHAT_HTTP_CODE）"
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"

  if [ "$CHAT_HTTP_CODE" = "401" ] && [ "$CHAT_ERROR_CODE" = "account_deactivated" ]; then
    echo "检测到 OpenAI 账号已停用（account_deactivated）。"
    echo "请登录 OpenAI 控制台检查账号状态，并在 $HOME/.env.video2note 中更新可用的 OPENAI_API_KEY。"
  fi

  if [ -n "$CHAT_ERROR_CODE" ]; then
    echo "error.code: $CHAT_ERROR_CODE"
  fi
  if [ -n "$CHAT_ERROR_MSG" ]; then
    echo "$CHAT_ERROR_MSG"
  else
    cat "$CHAT_OUT_FILE"
  fi
  exit 1
fi

if ! jq -e . "$CHAT_OUT_FILE" >/dev/null 2>&1; then
  echo "❌ ChatGPT 总结失败：返回内容不是合法 JSON"
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  cat "$CHAT_OUT_FILE"
  exit 1
fi

SUMMARY="$(jq -r '.choices[0].message.content // empty' "$CHAT_OUT_FILE")"
[ -n "$SUMMARY" ] && [ "$SUMMARY" != "null" ] || {
  echo "❌ ChatGPT 总结失败：返回内容中没有 choices[0].message.content"
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  cat "$CHAT_OUT_FILE"
  exit 1
}

rm -f "$CHAT_OUT_FILE"

########################################
# 9. 组装 Obsidian 笔记（根目录）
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

$SUMMARY

## 逐字稿

~~~text
$TEXT

上面是一个视频的逐字稿,可能有识别不准的字,帮我总结其内容,用markdown格式,标题最高使用二级标题（##），二级标题可出现多次.回复内容中不需要再赘述格式要求.
~~~
EOF
)

########################################
# 10. 写入 Obsidian
########################################
echo "### 4) 写入 Obsidian..."

OBSIDIAN_HTTP_CODE=$(echo "$NOTE_CONTENT" | curl -s -k \
  -w "%{http_code}" -o "$OBSIDIAN_OUT_FILE" \
  -X PUT "${OBSIDIAN_BASE_URL}/vault/${NOTE_PATH}" \
  -H "Authorization: Bearer ${OBSIDIAN_API_KEY}" \
  -H "Content-Type: text/markdown; charset=utf-8" \
  --data-binary @-)

if [[ "$OBSIDIAN_HTTP_CODE" != "200" && "$OBSIDIAN_HTTP_CODE" != "204" ]]; then
  echo "❌ Obsidian 写入失败"
  cat "$OBSIDIAN_OUT_FILE"
  exit 1
fi

rm -f "$OBSIDIAN_OUT_FILE"

########################################
# 11. 成功提示
########################################
echo
echo "### ✅ 完成"
echo "- 笔记路径（Vault 根目录）：\`$NOTE_PATH\`"
echo "- 本地中间文件目录：\`$RUN_DIR\`"
echo "- 本地逐字稿：\`$RUN_DIR/$TXT_FILENAME\`"
echo "- 分段目录：\`$SEGMENT_DIR\`"