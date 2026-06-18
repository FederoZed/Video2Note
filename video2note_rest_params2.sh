#!/bin/bash

set -euo pipefail

########################################
# 1. 输入参数（URL 或 本地文件）
########################################

INPUT_RAW="${1:-}"

if [ -z "$INPUT_RAW" ]; then
  echo "请通过第一个参数提供视频链接或本地文件路径。"
  exit 1
fi

# 去掉首行多余空白字符
INPUT_TRIMMED="$(printf '%s' "$INPUT_RAW" | head -n1 | tr -d '[:space:]')"

IS_URL=0
VIDEO_URL=""
SOURCE_FILE=""

if [[ "$INPUT_TRIMMED" == http* ]]; then
  IS_URL=1
  VIDEO_URL="$INPUT_TRIMMED"
else
  IS_URL=0
  SOURCE_FILE="$INPUT_RAW"
fi

echo "## 🎧 媒体转录到 Obsidian"
echo "- 输入类型：$([ "$IS_URL" -eq 1 ] && echo "URL" || echo "本地文件")"
if [ "$IS_URL" -eq 1 ]; then
  echo "- 源视频链接：\`$VIDEO_URL\`"
else
  echo "- 本地文件路径：\`$SOURCE_FILE\`"
fi
echo

########################################
# 2. 基本配置
########################################

WORKDIR="$HOME/Video2Note/work"
OBSIDIAN_BASE_URL="https://127.0.0.1:27124"

if [ -z "${OBSIDIAN_API_KEY:-}" ]; then
  echo "❌ 未找到环境变量 OBSIDIAN_API_KEY"
  exit 1
fi

if [ -z "${OPENAI_API_KEY:-}" ]; then
  echo "❌ 未找到环境变量 OPENAI_API_KEY"
  exit 1
fi

########################################
# 3. 准备工作目录
########################################

mkdir -p "$WORKDIR"
# 清空旧内容
find "$WORKDIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cd "$WORKDIR"

########################################
# 4. 下载或复制媒体文件
########################################

AUDIO_INPUT=""

if [ "$IS_URL" -eq 1 ]; then
  echo "### 1) 从 URL 下载音频 (yt-dlp)..."
  yt-dlp -x --audio-format mp3 --audio-quality 0 -o "%(title)s.%(ext)s" "$VIDEO_URL"

  AUDIO_FILE=$(ls -t *.mp3 2>/dev/null | head -n 1 || true)
  if [ -z "$AUDIO_FILE" ]; then
    echo "❌ yt-dlp 未能生成音频文件，请检查。"
    exit 1
  fi

  AUDIO_INPUT="$AUDIO_FILE"
  echo "下载成功: $AUDIO_INPUT"

else
  echo "### 1) 使用本地文件作为输入..."
  if [ ! -f "$SOURCE_FILE" ]; then
    echo "❌ 本地文件不存在：$SOURCE_FILE"
    exit 1
  fi

  BASENAME="$(basename "$SOURCE_FILE")"
  cp "$SOURCE_FILE" "$WORKDIR/$BASENAME"
  AUDIO_INPUT="$BASENAME"
  echo "已复制到工作目录: $AUDIO_INPUT"
fi

########################################
# 5. 压缩音频（16kbps 单声道 OGG）
########################################

echo
echo "### 2) 压缩音频为 OGG（opus / 16kbps / 单声道）..."

COMPRESSED_AUDIO="audio.ogg"

ffmpeg -y -loglevel error -i "$AUDIO_INPUT" -ac 1 -b:a 16k -c:a libopus "$COMPRESSED_AUDIO"

if [ ! -f "$COMPRESSED_AUDIO" ]; then
  echo "❌ ffmpeg 压缩失败，未生成 $COMPRESSED_AUDIO"
  exit 1
fi

echo "压缩后文件大小：$(du -h "$COMPRESSED_AUDIO" | awk '{print $1}')"
echo

########################################
# 6. 调用 OpenAI 音频转写接口（multipart）
########################################

echo "### 3) 云端 Whisper 识别字幕（multipart/form-data）..."

do_transcribe() {
  local MODEL="$1"
  curl --http1.1 --max-time 600 -s -w "%{http_code}" -o whisper_out.txt \
    -X POST "https://api.openai.com/v1/audio/transcriptions" \
    -H "Authorization: Bearer $OPENAI_API_KEY" \
    -H "Content-Type: multipart/form-data" \
    -F "file=@${COMPRESSED_AUDIO}" \
    -F "model=${MODEL}" \
    -F "response_format=text"
}

# 先试 whisper-1
HTTP_CODE=$(do_transcribe "whisper-1")

if [ "$HTTP_CODE" != "200" ]; then
  echo "⚠ whisper-1 返回 HTTP $HTTP_CODE，尝试切换到 gpt-4o-transcribe..."
  HTTP_CODE=$(do_transcribe "gpt-4o-transcribe")
fi

if [ "$HTTP_CODE" != "200" ]; then
  echo "❌ 转写接口调用失败，HTTP 状态码：$HTTP_CODE"
  echo "返回内容如下："
  echo '```'
  cat whisper_out.txt
  echo '```'
  exit 1
fi

TRANSCRIPT=$(cat whisper_out.txt)
rm -f whisper_out.txt

if [ -z "$TRANSCRIPT" ]; then
  echo "❌ 转写结果为空。"
  exit 1
fi

echo "转写成功，文本长度：${#TRANSCRIPT}"
echo

########################################
# 7. 保存逐字稿 txt
########################################

TS_TXT=$(date +"%y%m%d%H%M")
TXT_FILENAME="${TS_TXT}.txt"

echo "$TRANSCRIPT" > "$TXT_FILENAME"
echo "本地逐字稿保存为：$WORKDIR/$TXT_FILENAME"
echo

########################################
# 8. 调用 ChatGPT 做摘要
########################################

echo "### 4) 使用 ChatGPT 总结内容..."

REQ_JSON=$(jq -n --arg text "$TRANSCRIPT" '
{
  model: "gpt-5.1",
  messages: [
    {
      "role": "system",
      "content": "你是一个优秀的知识提取助手，输出内容必须是 Markdown 格式。"
    },
    {
      "role": "user",
      "content": "以下是媒体文件的逐字稿，请帮我总结：\n\n" + $text
    }
  ]
}')

SUMMARY=$(echo "$REQ_JSON" | curl -s \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: application/json" \
  -d @- | jq -r '.choices[0].message.content')

if [ -z "$SUMMARY" ] || [ "$SUMMARY" = "null" ]; then
  echo "❌ ChatGPT 总结失败。"
  exit 1
fi

echo "总结成功，长度：${#SUMMARY}"
echo

########################################
# 9. 写入 Obsidian
########################################

TS_NOTE=$(date +"%y%m%d%H%M%S")
FILENAME="${TS_NOTE}.md"
NOTE_PATH="$FILENAME"
TIMESTAMP_HUMAN=$(date +"%Y-%m-%d %H:%M:%S")

NOTE_CONTENT=$(cat <<EOF
---
created: $TIMESTAMP_HUMAN
source: "$([ "$IS_URL" -eq 1 ] && echo "$VIDEO_URL" || echo "$SOURCE_FILE")"
---
#review #flashcards #

$SUMMARY

# -=

EOF
)

echo "### 5) 创建 Obsidian 笔记..."

HTTP_CODE=$(echo "$NOTE_CONTENT" | curl -s -k -w "%{http_code}" -o obsidian_out.txt \
  -X PUT "${OBSIDIAN_BASE_URL}/vault/${NOTE_PATH}" \
  -H "Authorization: Bearer ${OBSIDIAN_API_KEY}" \
  -H "Content-Type: text/markdown; charset=utf-8" \
  --data-binary @-)

if [ "$HTTP_CODE" != "200" ] && [ "$HTTP_CODE" != "204" ]; then
  echo "❌ Obsidian API 调用失败，HTTP 状态码：$HTTP_CODE"
  echo "返回内容如下："
  echo '```'
  cat obsidian_out.txt
  echo '```'
  exit 1
fi

rm -f obsidian_out.txt

echo
echo "### ✅ 已创建笔记"
echo "- 笔记路径（Obsidian Vault 根目录）：\`$NOTE_PATH\`"
echo "- 本地逐字稿 txt 备份：\`$WORKDIR/$TXT_FILENAME\`"

