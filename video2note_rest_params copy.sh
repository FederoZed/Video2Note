#!/bin/bash

set -euo pipefail

# 仅使用命令行参数，不再从剪贴板读取
VIDEO_URL="${1:-}"

if [ -z "$VIDEO_URL" ]; then
  echo "请通过第一个参数提供视频链接。"
  exit 1
fi

VIDEO_URL="$(printf '%s' "$VIDEO_URL" | head -n1 | tr -d '[:space:]')"

if [ -z "$VIDEO_URL" ]; then
  echo "参数为空或未检测到视频链接。"
  exit 1
fi

# 简单校验一下是不是 URL（不是特别严格，只要是 http 开头就行）
if [[ "$VIDEO_URL" != http* ]]; then
  echo "参数内容看起来不像 URL：\`$VIDEO_URL\`"
  exit 1
fi

echo "## 🎧 视频转录到 Obsidian"
echo
echo "- 源视频链接：\`$VIDEO_URL\`"
echo

# === 你的配置 ===
WORKDIR="$HOME/Video2Note/work"
OBSIDIAN_BASE_URL="https://127.0.0.1:27124"
# OBSIDIAN_API_KEY、OPENAI_API_KEY 从环境变量里读
# =================

if [ -z "${OBSIDIAN_API_KEY:-}" ]; then
  echo "请先设置环境变量 OBSIDIAN_API_KEY（Obsidian Local REST API 插件里的 API Key）"
  exit 1
fi

if [ -z "${OPENAI_API_KEY:-}" ]; then
  echo "请先设置环境变量 OPENAI_API_KEY（OpenAI 的 Key）"
  exit 1
fi

# 清空工作目录，确保每次运行环境干净
if [ -d "$WORKDIR" ]; then
  find "$WORKDIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
fi
mkdir -p "$WORKDIR"
cd "$WORKDIR"

echo "### 1) 下载音频（yt-dlp + ffmpeg）..."
yt-dlp -x --audio-format mp3 --audio-quality 0 -o "%(title)s.%(ext)s" "$VIDEO_URL"

AUDIO_FILE=$(ls -t *.mp3 | head -n 1 || true)
if [ -z "$AUDIO_FILE" ]; then
  echo "没有找到下载好的 mp3 文件，请检查 yt-dlp 是否正常工作。"
  exit 1
fi

echo "原始 mp3 文件: $AUDIO_FILE"

echo
echo "### 1.1) 压缩音频为 OGG（opus 编码，单声道 48kbps）..."
COMPRESSED_AUDIO="audio.ogg"

ffmpeg -y -i "$AUDIO_FILE" -ac 1 -b:a 48k -c:a libopus "$COMPRESSED_AUDIO"

if [ ! -f "$COMPRESSED_AUDIO" ]; then
  echo "音频压缩失败，未生成 OGG 文件"
  exit 1
fi

echo "压缩后的音频: $COMPRESSED_AUDIO"
echo

echo "### 2) 使用云端 Whisper 识别字幕（OpenAI API）..."
WHISPER_HTTP_CODE=$(curl --http1.1 --max-time 300 -w "%{http_code}" -o whisper_out.txt \
  -X POST "https://api.openai.com/v1/audio/transcriptions" \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: multipart/form-data" \
  -F "file=@${COMPRESSED_AUDIO}" \
  -F "model=whisper-1" \
  -F "response_format=text")

echo "Whisper HTTP 状态码: $WHISPER_HTTP_CODE"

if [ "$WHISPER_HTTP_CODE" != "200" ]; then
  echo
  echo "Whisper API 调用失败，返回内容如下："
  echo '```'
  cat whisper_out.txt
  echo '```'
  exit 1
fi

TRANSCRIPT=$(cat whisper_out.txt)
rm -f whisper_out.txt

if [ -z "$TRANSCRIPT" ]; then
  echo "Whisper API 返回为空，请检查。"
  exit 1
fi

echo "Whisper 调用结束，转写文本长度: ${#TRANSCRIPT} 字符"
TEXT="$TRANSCRIPT"

echo
echo "### 2.1) 保存逐字稿 txt（YYMMDDHHmm.txt，本地备份）..."
TS_TXT=$(date +"%y%m%d%H%M")
TXT_FILENAME="${TS_TXT}.txt"
echo "$TEXT" > "$TXT_FILENAME"
echo "本地逐字稿文件: $WORKDIR/$TXT_FILENAME"

echo
echo "### 3) 使用 ChatGPT 总结..."
CHAT_REQUEST_JSON=$(jq -n --arg text "$TEXT" '
{
  model: "gpt-5.1",
  messages: [
    {
      role: "system",
      content: "你是一个优秀的知识提取助手，输出内容必须是 Markdown 格式。"
    },
    {
      role: "user",
      content: "以下是一个视频的逐字稿，请帮我总结其内容：\n\n" + $text
    }
  ]
}')

SUMMARY=$(echo "$CHAT_REQUEST_JSON" | curl -s https://api.openai.com/v1/chat/completions \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: application/json" \
  -d @- | jq -r '.choices[0].message.content')

if [ -z "$SUMMARY" ] || [ "$SUMMARY" = "null" ]; then
  echo "ChatGPT 总结失败，请检查返回结果。"
  exit 1
fi

echo "ChatGPT 总结完成，摘要长度: ${#SUMMARY} 字符"

TIMESTAMP_HUMAN=$(date +"%Y-%m-%d %H:%M:%S")
# 笔记文件名格式：YYMMDDHHmmss.md
TS_NOTE=$(date +"%y%m%d%H%M%S")
NOTE_BASENAME="$TS_NOTE"
FILENAME="${NOTE_BASENAME}.md"
NOTE_PATH="${FILENAME}"   # 写入 MyNotes 根目录

echo
echo "### 4) 组装要发给 Obsidian 的 Markdown 内容..."
NOTE_CONTENT=$(cat <<EOF
---
created: $TIMESTAMP_HUMAN
source: "$VIDEO_URL"
---
#review #flashcards #

$SUMMARY

# -=

EOF
)

echo "### 5) 通过 Local REST API 创建 Obsidian 笔记..."

OBSIDIAN_HTTP_CODE=$(echo "$NOTE_CONTENT" | curl -s -k -w "%{http_code}" -o obsidian_out.txt \
  -X PUT "${OBSIDIAN_BASE_URL}/vault/${NOTE_PATH}" \
  -H "Authorization: Bearer ${OBSIDIAN_API_KEY}" \
  -H "Content-Type: text/markdown; charset=utf-8" \
  --data-binary @-)

echo "Obsidian HTTP 状态码: $OBSIDIAN_HTTP_CODE"

if [ "$OBSIDIAN_HTTP_CODE" != "200" ] && [ "$OBSIDIAN_HTTP_CODE" != "204" ]; then
  echo
  echo "Obsidian API 调用失败，返回内容如下："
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
