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
WHISPER_OUT_FILE="${RUN_TS}.whisper.out.json"
WHISPER_CURL_ERR_FILE="${RUN_TS}.whisper.curl.err.txt"
OBSIDIAN_OUT_FILE="${RUN_TS}.obsidian.out.txt"
MAX_TRANSCRIBE_BYTES=24900000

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
# 6. 转写
########################################
echo "### 2) 转写..."

WHISPER_CURL_EXIT_CODE=0
WHISPER_HTTP_CODE="$(curl -sS --http1.1 --connect-timeout 20 --max-time 300 \
  --retry 3 --retry-delay 2 --retry-all-errors \
  -w "%{http_code}" -o "$WHISPER_OUT_FILE" \
  -X POST "https://api.openai.com/v1/audio/transcriptions" \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -F "file=@${COMPRESSED_AUDIO};type=audio/mpeg" \
  -F "model=gpt-4o-transcribe" \
  -F "chunking_strategy=auto" \
  -F "response_format=json" \
  2> "$WHISPER_CURL_ERR_FILE")" || WHISPER_CURL_EXIT_CODE=$?

if [ "$WHISPER_CURL_EXIT_CODE" -ne 0 ]; then
  echo "❌ 转写调用失败（网络或 TLS 错误）"
  echo "curl 退出码：$WHISPER_CURL_EXIT_CODE"
  echo "音频文件：$RUN_DIR/$COMPRESSED_AUDIO"
  echo "音频大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"
  echo "错误日志：$RUN_DIR/$WHISPER_CURL_ERR_FILE"
  if [ -s "$WHISPER_CURL_ERR_FILE" ]; then
    cat "$WHISPER_CURL_ERR_FILE"
  fi
  exit 1
fi

rm -f "$WHISPER_CURL_ERR_FILE"

if [ "$WHISPER_HTTP_CODE" != "200" ]; then
  WHISPER_ERROR_CODE="$(jq -r '.error.code // empty' "$WHISPER_OUT_FILE" 2>/dev/null || true)"
  WHISPER_ERROR_MSG="$(jq -r '.error.message // empty' "$WHISPER_OUT_FILE" 2>/dev/null || true)"

  echo "❌ 转写调用失败（HTTP $WHISPER_HTTP_CODE）"
  echo "音频文件：$RUN_DIR/$COMPRESSED_AUDIO"
  echo "音频大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"

  if [ "$WHISPER_HTTP_CODE" = "401" ] && [ "$WHISPER_ERROR_CODE" = "account_deactivated" ]; then
    echo "检测到 OpenAI 账号已停用（account_deactivated）。"
    echo "请登录 OpenAI 控制台检查账号状态，并在 $HOME/.env.video2note 中更新可用的 OPENAI_API_KEY。"
  fi

  if [ -n "$WHISPER_ERROR_MSG" ]; then
    echo "$WHISPER_ERROR_MSG"
  else
    cat "$WHISPER_OUT_FILE"
  fi
  exit 1
fi

if ! jq -e . "$WHISPER_OUT_FILE" >/dev/null 2>&1; then
  echo "❌ 转写返回内容不是合法 JSON"
  echo "响应文件：$RUN_DIR/$WHISPER_OUT_FILE"
  cat "$WHISPER_OUT_FILE"
  exit 1
fi

TEXT="$(jq -r '.text // empty' "$WHISPER_OUT_FILE")"
rm -f "$WHISPER_OUT_FILE"

[ -n "$TEXT" ] || { echo "❌ 转写返回为空"; exit 1; }

echo "转写完成，文本长度：${#TEXT}"
echo

########################################
# 7. 保存逐字稿
########################################
TXT_FILENAME="${RUN_TS}.txt"
echo "$TEXT" > "$TXT_FILENAME"

echo "逐字稿已保存：$RUN_DIR/$TXT_FILENAME"
echo

########################################
# 8. 组装 Obsidian 笔记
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
# 9. 写入 Obsidian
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
# 10. 成功提示
########################################
echo
echo "### ✅ 完成"
echo "- 笔记路径（Vault 根目录）：\`$NOTE_PATH\`"
echo "- 本地中间文件目录：\`$RUN_DIR\`"
echo "- 本地逐字稿：\`$RUN_DIR/$TXT_FILENAME\`"
