#!/bin/bash
# 说明：shebang 必须放在第一行，确保系统用 bash 执行这个脚本。

# 安全模式：
# -e: 任一命令失败立即退出。
# -u: 使用未定义变量时报错。
# -o pipefail: 管道中任一子命令失败都算失败。
set -euo pipefail

########################################
# 0. 加载独立 env 文件
########################################
# 指定保存 OpenAI 和 Obsidian API Key 的独立环境变量文件路径。
ENV_FILE="$HOME/.env.video2note"
# 如果 env 文件存在，则加载里面的环境变量。
if [ -f "$ENV_FILE" ]; then
  # 临时开启自动导出，让 env 文件中的变量可以被 curl、yt-dlp 等子进程继承。
  set -a
  # 读取 env 文件中的 OPENAI_API_KEY、OBSIDIAN_API_KEY 等配置。
  source "$ENV_FILE"
  # 关闭自动导出，避免后续普通变量被意外暴露给子进程。
  set +a
fi

# 强制检查 OPENAI_API_KEY 是否存在，不存在则立即退出。
: "${OPENAI_API_KEY:?未设置 OPENAI_API_KEY}"
# 强制检查 OBSIDIAN_API_KEY 是否存在，不存在则立即退出。
: "${OBSIDIAN_API_KEY:?未设置 OBSIDIAN_API_KEY}"

########################################
# 1. 从第一个命令行参数读取远程视频 URL
########################################
# 读取外部请求传入的第一个参数；这个脚本只接受 URL，不处理任何非 URL 输入。
INPUT_RAW="${1:-}"

# 判断第一个参数是否为空。
if [ -z "$INPUT_RAW" ]; then
  # 输出缺少参数的错误提示。
  echo "❌ 请通过第一个参数提供视频链接。"
  # 以失败状态退出脚本。
  exit 1
fi

# 只从第一个参数中提取第一行内容，并去掉首尾空白，避免外部请求附带换行。
INPUT_TRIMMED="$(printf '%s' "$INPUT_RAW" | tr '\r' '\n' | sed -n '/[^[:space:]]/ { s/^[[:space:]]*//; s/[[:space:]]*$//; p; q; }')"
# 从清理后的参数中提取第一个 http 或 https URL。
VIDEO_URL="$(printf '%s' "$INPUT_TRIMMED" | grep -Eo 'https?://[^[:space:]]+' | head -n1 || true)"

# 判断是否成功提取到 URL。
if [ -z "$VIDEO_URL" ]; then
  # 输出 URL 提取失败提示。
  echo "❌ 参数为空或未检测到 http/https 视频链接。"
  # 输出原始参数，方便接口调用方排查。
  echo "原始参数：$INPUT_RAW"
  # 以失败状态退出脚本。
  exit 1
fi

# 校验 URL 必须以 http 或 https 开头；这里只考虑远程视频，不接受本地路径。
if [[ "$VIDEO_URL" != http://* && "$VIDEO_URL" != https://* ]]; then
  # 输出 URL 格式错误提示。
  echo "❌ 参数内容看起来不像 URL：$VIDEO_URL"
  # 以失败状态退出脚本。
  exit 1
fi

# 记录写入 Obsidian frontmatter 的来源地址。
SOURCE_REF="$VIDEO_URL"

# 输出脚本主标题。
echo "## 🎧 远程视频转录到 Obsidian"
# 输出空行，让日志排版更清楚。
echo
# 输出当前处理的远程视频链接。
echo "- 网络链接：\`$VIDEO_URL\`"
# 输出空行，隔开后续步骤。
echo

########################################
# 2. 基础配置
########################################
# 设置所有运行中间文件的根目录。
WORKDIR="$HOME/Video2Note/work"
# 设置 Obsidian Local REST API 的本地 HTTPS 地址。
OBSIDIAN_BASE_URL="https://127.0.0.1:27124"
# 生成本次运行时间戳，用于命名目录和中间文件。
RUN_TS="$(date +"%y%m%d%H%M%S")"
# 设置转写接口上传文件大小上限，略低于 25 MB，给 multipart 请求留余量。
MAX_TRANSCRIBE_BYTES=24900000
# 设置每个音频分段最大时长，为转写接口的单段处理能力留出安全余量。
MAX_SEGMENT_SECONDS=1200

# 确保中间文件根目录存在。
mkdir -p "$WORKDIR"

########################################
# 3. 获取远程视频标题并准备运行目录
########################################
# 输出获取标题步骤。
echo "### 0) 获取视频标题..."
# 使用 yt-dlp 获取远程视频标题；失败时返回空字符串，不中断脚本。
VIDEO_TITLE="$(yt-dlp --print title "$VIDEO_URL" | head -n1 || true)"
# 如果标题为空，则使用默认标题。
VIDEO_TITLE="${VIDEO_TITLE:-未命名视频}"
# 输出最终采用的视频标题。
echo "视频标题：$VIDEO_TITLE"
# 输出空行，隔开下一段日志。
echo

# 清理标题中的换行、斜杠、冒号和多余空白，把它转换成安全目录名。
RUN_TITLE_SAFE="$(echo "$VIDEO_TITLE" | tr '\r\n' '  ' | sed -E 's/[\/:]/_/g; s/[[:space:]]+/_/g; s/^_+//; s/_+$//')"
# 如果清理后的标题为空，则使用 untitled 兜底。
RUN_TITLE_SAFE="${RUN_TITLE_SAFE:-untitled}"

# 组合本次运行的专属目录，避免不同请求互相覆盖中间文件。
RUN_DIR="$WORKDIR/${RUN_TS}_${RUN_TITLE_SAFE}"
# 设置原始 mp3 音频文件名。
RAW_AUDIO_FILE="${RUN_TS}.mp3"
# 设置压缩后的 mp3 音频文件名。
COMPRESSED_AUDIO="${RUN_TS}.compressed.mp3"
# 设置 ChatGPT 总结响应 JSON 文件名。
CHAT_OUT_FILE="${RUN_TS}.chat.out.json"
# 设置 ChatGPT curl 错误日志文件名。
CHAT_CURL_ERR_FILE="${RUN_TS}.chat.curl.err.txt"
# 设置 Obsidian 写入响应文件名。
OBSIDIAN_OUT_FILE="${RUN_TS}.obsidian.out.txt"

# 创建本次运行目录。
mkdir -p "$RUN_DIR"
# 进入本次运行目录，让所有中间文件集中保存。
cd "$RUN_DIR"

# 输出中间文件目录，方便排查。
echo "中间文件目录：$RUN_DIR"
# 输出空行，隔开下一段日志。
echo

########################################
# 4. 下载远程视频音频
########################################
# 输出下载音频步骤。
echo "### 1) 下载音频（yt-dlp → mp3）..."
# 把后续统一使用的音频文件变量指向原始 mp3 文件名。
AUDIO_FILE="$RAW_AUDIO_FILE"
# 使用 yt-dlp 下载远程视频音频并转换为 mp3，输出文件名由时间戳决定。
yt-dlp -x --audio-format mp3 --audio-quality 0 -o "${RUN_TS}.%(ext)s" "$VIDEO_URL"

# 检查音频文件变量是否为空。
if [ -z "$AUDIO_FILE" ]; then
  # 输出未找到音频文件的错误提示。
  echo "❌ 未找到 mp3 文件"
  # 以失败状态退出脚本。
  exit 1
fi

# 检查 yt-dlp 是否真正生成了目标 mp3 文件。
if [ ! -f "$AUDIO_FILE" ]; then
  # 输出音频文件不存在的错误提示。
  echo "❌ yt-dlp 未生成预期的 mp3 文件：$AUDIO_FILE"
  # 以失败状态退出脚本。
  exit 1
fi

# 输出原始音频文件名。
echo "音频文件：$AUDIO_FILE"
# 输出空行，隔开下一段日志。
echo

########################################
# 5. 压缩音频
########################################
# 输出压缩音频步骤。
echo "### 1.1) 压缩音频（mp3 / mono / 自适应码率）..."
# 初始化压缩后音频大小变量。
COMPRESSED_AUDIO_SIZE_BYTES=""
# 初始化最终采用的压缩码率变量。
COMPRESSED_AUDIO_BITRATE=""

# 依次尝试多个码率，从较高音质到较小体积逐步降低。
for BITRATE in 48k 32k 24k 16k; do
  # 输出当前尝试的压缩码率。
  echo "尝试压缩码率：$BITRATE"
  # 使用 ffmpeg 压缩音频为单声道、16k 采样率，并移除元数据以减小体积。
  ffmpeg -y -i "$AUDIO_FILE" -vn -map_metadata -1 -id3v2_version 3 -ac 1 -ar 16000 -b:a "$BITRATE" -c:a libmp3lame "$COMPRESSED_AUDIO"

  # 检查压缩文件是否生成，未生成则立即退出。
  [ -f "$COMPRESSED_AUDIO" ] || { echo "❌ 音频压缩失败"; exit 1; }

  # 读取压缩后文件大小，并去掉 wc 输出中的空白字符。
  COMPRESSED_AUDIO_SIZE_BYTES="$(wc -c < "$COMPRESSED_AUDIO" | tr -d '[:space:]')"
  # 判断压缩后的音频大小是否低于转写接口上传限制。
  if [ "$COMPRESSED_AUDIO_SIZE_BYTES" -lt "$MAX_TRANSCRIBE_BYTES" ]; then
    # 记录成功满足大小限制的码率。
    COMPRESSED_AUDIO_BITRATE="$BITRATE"
    # 找到合适码率后停止继续降低音质。
    break
  fi
done

# 判断是否成功找到可用压缩码率。
if [ -z "$COMPRESSED_AUDIO_BITRATE" ]; then
  # 输出压缩失败原因。
  echo "❌ 压缩后音频仍超过转写接口大小限制"
  # 输出压缩音频文件路径。
  echo "音频文件：$RUN_DIR/$COMPRESSED_AUDIO"
  # 输出压缩后文件大小。
  echo "音频大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"
  # 输出接口大小限制说明。
  echo "当前 OpenAI 转写接口要求上传文件小于 25 MB。"
  # 以失败状态退出脚本。
  exit 1
fi

# 输出压缩完成后的文件名。
echo "压缩完成：$COMPRESSED_AUDIO"
# 输出最终采用的压缩码率。
echo "压缩码率：$COMPRESSED_AUDIO_BITRATE"
# 输出压缩后文件大小。
echo "压缩后大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"
# 输出空行，隔开下一段日志。
echo

########################################
# 6. 读取音频时长并切分音频
########################################
# 输出检查音频时长步骤。
echo "### 1.2) 检查音频时长..."
# 使用 ffprobe 读取压缩音频时长；失败时返回空值。
AUDIO_DURATION_RAW="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$COMPRESSED_AUDIO" || true)"
# 把音频时长四舍五入为整数秒；解析失败时兜底为 0。
AUDIO_DURATION_SECONDS="$(printf '%.0f' "${AUDIO_DURATION_RAW:-0}" 2>/dev/null || echo 0)"

# 判断音频时长是否读取成功。
if [ "$AUDIO_DURATION_SECONDS" -le 0 ]; then
  # 输出无法读取音频时长的错误提示。
  echo "❌ 无法读取音频时长"
  # 以失败状态退出脚本。
  exit 1
fi

# 输出音频总时长。
echo "音频时长：${AUDIO_DURATION_SECONDS} 秒"
# 输出空行，隔开下一段日志。
echo

# 输出切分音频步骤。
echo "### 1.3) 切分音频..."
# 设置分段音频输出目录。
SEGMENT_DIR="$RUN_DIR/segments"
# 创建分段目录。
mkdir -p "$SEGMENT_DIR"
# 初始化分段文件数组。
SEGMENT_FILES=()

# 判断音频是否需要切分。
if [ "$AUDIO_DURATION_SECONDS" -le "$MAX_SEGMENT_SECONDS" ]; then
  # 输出无需切分提示。
  echo "音频时长未超过 ${MAX_SEGMENT_SECONDS} 秒，无需切分"
  # 复制压缩音频为标准分段文件名，统一后续处理逻辑。
  cp "$COMPRESSED_AUDIO" "$SEGMENT_DIR/segment_000.mp3"
else
  # 输出开始切分提示。
  echo "音频超过 ${MAX_SEGMENT_SECONDS} 秒，开始切分"
  # 按固定时长切分音频，并保持原编码复制以减少耗时。
  ffmpeg -y -i "$COMPRESSED_AUDIO" -f segment -segment_time "$MAX_SEGMENT_SECONDS" -c copy "$SEGMENT_DIR/segment_%03d.mp3"
fi

# 遍历所有分段文件，使用 print0/read -d 兼容路径中的特殊字符。
while IFS= read -r -d '' file; do
  # 把当前分段路径追加到数组。
  SEGMENT_FILES+=("$file")
# 使用 find 找到分段文件并按名称排序。
done < <(find "$SEGMENT_DIR" -maxdepth 1 -type f -name 'segment_*.mp3' -print0 | sort -z)

# 检查是否至少生成了一个分段文件。
if [ "${#SEGMENT_FILES[@]}" -eq 0 ]; then
  # 输出切分失败提示。
  echo "❌ 切分失败，未生成任何分段文件"
  # 以失败状态退出脚本。
  exit 1
fi

# 输出分段数量。
echo "切分完成，共 ${#SEGMENT_FILES[@]} 段"
# 遍历每个分段，用于打印时长。
for seg in "${SEGMENT_FILES[@]}"; do
  # 读取当前分段时长；失败时返回空值。
  SEG_DUR_RAW="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$seg" || true)"
  # 把当前分段时长转换为整数秒。
  SEG_DUR_SEC="$(printf '%.0f' "${SEG_DUR_RAW:-0}" 2>/dev/null || echo 0)"
  # 输出当前分段文件名和时长。
  echo "- $(basename "$seg") : ${SEG_DUR_SEC} 秒"
done
# 输出空行，隔开下一段日志。
echo

########################################
# 7. 分段调用 OpenAI 音频转写接口
########################################
# 输出转写步骤。
echo "### 2) 转写（分段）..."
# 初始化完整逐字稿文本。
ALL_TEXT=""
# 初始化当前分段序号。
SEG_INDEX=0
# 记录总分段数。
TOTAL_SEGMENTS="${#SEGMENT_FILES[@]}"

# 遍历所有音频分段，逐个调用转写接口。
for SEG in "${SEGMENT_FILES[@]}"; do
  # 当前分段序号加 1。
  SEG_INDEX=$((SEG_INDEX + 1))
  # 提取当前分段文件名。
  SEG_BASENAME="$(basename "$SEG")"
  # 设置当前分段转写响应 JSON 文件路径。
  SEG_OUT_FILE="$RUN_DIR/${SEG_BASENAME}.transcribe.json"
  # 设置当前分段 curl 错误日志文件路径。
  SEG_ERR_FILE="$RUN_DIR/${SEG_BASENAME}.transcribe.err.txt"

  # 输出当前转写进度。
  echo "[$SEG_INDEX/$TOTAL_SEGMENTS] 正在转写：$SEG_BASENAME"

  # 初始化 curl 退出码。
  TRANSCRIBE_CURL_EXIT_CODE=0
  # 调用 OpenAI 音频转写接口，响应体写入文件，HTTP 状态码写入变量。
  TRANSCRIBE_HTTP_CODE="$(curl -sS --http1.1 --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 2 --retry-all-errors -w "%{http_code}" -o "$SEG_OUT_FILE" -X POST "https://api.openai.com/v1/audio/transcriptions" -H "Authorization: Bearer $OPENAI_API_KEY" -F "file=@${SEG};type=audio/mpeg" -F "model=gpt-4o-transcribe" -F "chunking_strategy=auto" -F "response_format=json" 2> "$SEG_ERR_FILE")" || TRANSCRIBE_CURL_EXIT_CODE=$?

  # 判断 curl 本身是否失败。
  if [ "$TRANSCRIBE_CURL_EXIT_CODE" -ne 0 ]; then
    # 输出网络层调用失败提示。
    echo "❌ 音频转写调用失败（网络或 TLS 错误）：$SEG_BASENAME"
    # 输出 curl 退出码。
    echo "curl 退出码：$TRANSCRIBE_CURL_EXIT_CODE"
    # 输出错误日志路径。
    echo "错误日志：$SEG_ERR_FILE"
    # 如果错误日志非空，则打印内容。
    if [ -s "$SEG_ERR_FILE" ]; then
      # 打印 curl 错误日志。
      cat "$SEG_ERR_FILE"
    fi
    # 以失败状态退出脚本。
    exit 1
  fi

  # 转写调用成功后删除 curl 错误日志文件。
  rm -f "$SEG_ERR_FILE"

  # 判断转写接口 HTTP 状态码是否成功。
  if [ "$TRANSCRIBE_HTTP_CODE" != "200" ]; then
    # 尝试读取 API 错误代码。
    SEG_ERROR_CODE="$(jq -r '.error.code // empty' "$SEG_OUT_FILE" 2>/dev/null || true)"
    # 尝试读取 API 错误消息。
    SEG_ERROR_MSG="$(jq -r '.error.message // empty' "$SEG_OUT_FILE" 2>/dev/null || true)"

    # 输出 HTTP 层失败提示。
    echo "❌ 音频转写调用失败（HTTP $TRANSCRIBE_HTTP_CODE）：$SEG_BASENAME"
    # 特别识别账号停用错误。
    if [ "$TRANSCRIBE_HTTP_CODE" = "401" ] && [ "$SEG_ERROR_CODE" = "account_deactivated" ]; then
      # 输出账号停用提示。
      echo "检测到 OpenAI 账号已停用（account_deactivated）。"
      # 提醒检查 API Key。
      echo "请检查 OPENAI_API_KEY。"
    fi

    # 如果 API 返回了错误消息，则优先输出错误消息。
    if [ -n "$SEG_ERROR_MSG" ]; then
      # 输出 API 错误消息。
      echo "$SEG_ERROR_MSG"
    else
      # 否则打印完整响应体。
      cat "$SEG_OUT_FILE"
    fi
    # 以失败状态退出脚本。
    exit 1
  fi

  # 校验转写响应是否为合法 JSON。
  if ! jq -e . "$SEG_OUT_FILE" >/dev/null 2>&1; then
    # 输出 JSON 校验失败提示。
    echo "❌ 音频转写返回内容不是合法 JSON：$SEG_BASENAME"
    # 打印原始响应内容。
    cat "$SEG_OUT_FILE"
    # 以失败状态退出脚本。
    exit 1
  fi

  # 从转写响应中提取当前分段文本。
  TEXT_PART="$(jq -r '.text // empty' "$SEG_OUT_FILE")"

  # 判断当前分段文本是否为空。
  if [ -z "$TEXT_PART" ]; then
    # 输出空转写结果提示。
    echo "❌ 音频转写返回为空：$SEG_BASENAME"
    # 以失败状态退出脚本。
    exit 1
  fi

  # 如果完整逐字稿还是空，则直接赋值。
  if [ -z "$ALL_TEXT" ]; then
    # 写入第一段文本。
    ALL_TEXT="$TEXT_PART"
  else
    # 后续分段用空行隔开后追加。
    ALL_TEXT="${ALL_TEXT}"$'\n\n'"$TEXT_PART"
  fi

  # 删除当前分段转写响应文件。
  rm -f "$SEG_OUT_FILE"
done

# 把拼接后的所有分段文本作为最终逐字稿。
TEXT="$ALL_TEXT"
# 校验最终逐字稿非空。
[ -n "$TEXT" ] || { echo "❌ 全部分段转写后结果为空"; exit 1; }

# 输出转写完成提示。
echo "全部转写完成，文本长度：${#TEXT}"
# 输出空行，隔开下一段日志。
echo

########################################
# 8. 保存逐字稿
########################################
# 设置逐字稿本地文本文件名。
TXT_FILENAME="${RUN_TS}.txt"
# 把完整逐字稿写入本地 txt 文件。
echo "$TEXT" > "$TXT_FILENAME"
# 输出逐字稿保存路径。
echo "逐字稿已保存：$RUN_DIR/$TXT_FILENAME"
# 输出空行，隔开下一段日志。
echo

########################################
# 9. ChatGPT 总结
########################################
# 输出总结步骤。
echo "### 3) ChatGPT 总结..."

# 使用 heredoc 定义总结提示词；单引号 EOF 表示不展开其中变量。
PROMPT=$(cat <<'EOF'
以下是一个音视频的逐字稿，可能有识别不准的字,请你以 Markdown 格式完成总结,标题最高使用二级标题（##），二级标题可出现多次；回复内容中不需要再赘述格式要求.
EOF
)

# 使用 jq 安全构造 Chat Completions 请求 JSON。
CHAT_JSON=$(jq -n --arg prompt "$PROMPT" --arg text "$TEXT" '{ model: "gpt-5.5", messages: [ { "role": "system", "content": "你是一个专业的知识整理助手。" }, { "role": "user", "content": ($prompt + "\n\n" + $text) } ] }')

# 初始化 ChatGPT curl 退出码。
CHAT_CURL_EXIT_CODE=0
# 调用 OpenAI Chat Completions 接口，响应体写入文件，HTTP 状态码写入变量。
CHAT_HTTP_CODE="$(echo "$CHAT_JSON" | curl -sS --http1.1 --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 2 --retry-all-errors -w "%{http_code}" -o "$CHAT_OUT_FILE" https://api.openai.com/v1/chat/completions -H "Authorization: Bearer $OPENAI_API_KEY" -H "Content-Type: application/json" -d @- 2> "$CHAT_CURL_ERR_FILE")" || CHAT_CURL_EXIT_CODE=$?

# 判断 ChatGPT curl 本身是否失败。
if [ "$CHAT_CURL_EXIT_CODE" -ne 0 ]; then
  # 输出网络层调用失败提示。
  echo "❌ ChatGPT 总结调用失败（网络或连接错误）"
  # 输出 curl 退出码。
  echo "curl 退出码：$CHAT_CURL_EXIT_CODE"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 输出错误日志路径。
  echo "错误日志：$RUN_DIR/$CHAT_CURL_ERR_FILE"
  # 如果错误日志非空，则打印内容。
  if [ -s "$CHAT_CURL_ERR_FILE" ]; then
    # 打印 curl 错误日志。
    cat "$CHAT_CURL_ERR_FILE"
  fi
  # 如果响应文件非空，则打印内容。
  if [ -s "$CHAT_OUT_FILE" ]; then
    # 输出返回内容标题。
    echo "返回内容："
    # 打印 ChatGPT 响应内容。
    cat "$CHAT_OUT_FILE"
  fi
  # 以失败状态退出脚本。
  exit 1
fi

# ChatGPT 调用成功后删除 curl 错误日志文件。
rm -f "$CHAT_CURL_ERR_FILE"

# 判断 HTTP 状态码是否为 000，通常表示没有建立有效 HTTP 连接。
if [ "$CHAT_HTTP_CODE" = "000" ]; then
  # 输出连接失败提示。
  echo "❌ ChatGPT 总结调用失败（HTTP 000，通常表示连接失败）"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 如果响应文件非空，则打印内容。
  if [ -s "$CHAT_OUT_FILE" ]; then
    # 输出返回内容标题。
    echo "返回内容："
    # 打印响应内容。
    cat "$CHAT_OUT_FILE"
  fi
  # 以失败状态退出脚本。
  exit 1
fi

# 判断 ChatGPT API HTTP 状态码是否成功。
if [ "$CHAT_HTTP_CODE" != "200" ]; then
  # 尝试读取 API 错误代码。
  CHAT_ERROR_CODE="$(jq -r '.error.code // empty' "$CHAT_OUT_FILE" 2>/dev/null || true)"
  # 尝试读取 API 错误消息。
  CHAT_ERROR_MSG="$(jq -r '.error.message // empty' "$CHAT_OUT_FILE" 2>/dev/null || true)"

  # 输出 HTTP 层调用失败提示。
  echo "❌ ChatGPT 总结调用失败（HTTP $CHAT_HTTP_CODE）"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"

  # 特别识别账号停用错误。
  if [ "$CHAT_HTTP_CODE" = "401" ] && [ "$CHAT_ERROR_CODE" = "account_deactivated" ]; then
    # 输出账号停用提示。
    echo "检测到 OpenAI 账号已停用（account_deactivated）。"
    # 提醒更新 API Key。
    echo "请登录 OpenAI 控制台检查账号状态，并在 $HOME/.env.video2note 中更新可用的 OPENAI_API_KEY。"
  fi

  # 如果错误代码非空，则输出错误代码。
  if [ -n "$CHAT_ERROR_CODE" ]; then
    # 输出 API 错误代码。
    echo "error.code: $CHAT_ERROR_CODE"
  fi
  # 如果错误消息非空，则输出错误消息。
  if [ -n "$CHAT_ERROR_MSG" ]; then
    # 输出 API 错误消息。
    echo "$CHAT_ERROR_MSG"
  else
    # 否则打印完整响应体。
    cat "$CHAT_OUT_FILE"
  fi
  # 以失败状态退出脚本。
  exit 1
fi

# 校验 ChatGPT 响应是否为合法 JSON。
if ! jq -e . "$CHAT_OUT_FILE" >/dev/null 2>&1; then
  # 输出 JSON 校验失败提示。
  echo "❌ ChatGPT 总结失败：返回内容不是合法 JSON"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 打印原始响应内容。
  cat "$CHAT_OUT_FILE"
  # 以失败状态退出脚本。
  exit 1
fi

# 从 ChatGPT 响应 JSON 中提取总结正文。
SUMMARY="$(jq -r '.choices[0].message.content // empty' "$CHAT_OUT_FILE")"
# 校验总结正文非空且不是字符串 null。
[ -n "$SUMMARY" ] && [ "$SUMMARY" != "null" ] || {
  # 输出缺少总结正文的错误提示。
  echo "❌ ChatGPT 总结失败：返回内容中没有 choices[0].message.content"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 打印完整响应内容。
  cat "$CHAT_OUT_FILE"
  # 以失败状态退出脚本。
  exit 1
}

# 删除 ChatGPT 响应文件。
rm -f "$CHAT_OUT_FILE"

########################################
# 10. 组装 Obsidian 笔记
########################################
# 生成适合写入 frontmatter 的可读创建时间。
TIMESTAMP_HUMAN="$(date +"%Y-%m-%d %H:%M:%S")"
# 生成笔记文件名使用的时间戳。
TS_NOTE="$(date +"%y%m%d%H%M%S")"
# 生成 Obsidian Vault 根目录下的笔记路径。
NOTE_PATH="${TS_NOTE}.md"

# 使用 heredoc 组装最终写入 Obsidian 的 Markdown 内容。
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
# 11. 写入 Obsidian
########################################
# 输出写入 Obsidian 步骤。
echo "### 4) 写入 Obsidian..."
# 调用 Obsidian Local REST API，把 Markdown 内容写入 Vault 根目录指定笔记文件。
OBSIDIAN_HTTP_CODE=$(echo "$NOTE_CONTENT" | curl -s -k -w "%{http_code}" -o "$OBSIDIAN_OUT_FILE" -X PUT "${OBSIDIAN_BASE_URL}/vault/${NOTE_PATH}" -H "Authorization: Bearer ${OBSIDIAN_API_KEY}" -H "Content-Type: text/markdown; charset=utf-8" --data-binary @-)

# 判断 Obsidian 写入是否成功。
if [[ "$OBSIDIAN_HTTP_CODE" != "200" && "$OBSIDIAN_HTTP_CODE" != "204" ]]; then
  # 输出写入失败提示。
  echo "❌ Obsidian 写入失败"
  # 打印 Obsidian API 返回内容。
  cat "$OBSIDIAN_OUT_FILE"
  # 以失败状态退出脚本。
  exit 1
fi

# 删除 Obsidian 响应文件。
rm -f "$OBSIDIAN_OUT_FILE"

########################################
# 12. 成功提示
########################################
# 输出空行，让最终成功提示更醒目。
echo
# 输出完成标题。
echo "### ✅ 完成"
# 输出 Obsidian 笔记路径。
echo "- 笔记路径（Vault 根目录）：\`$NOTE_PATH\`"
# 输出本地中间文件目录。
echo "- 本地中间文件目录：\`$RUN_DIR\`"
# 输出本地逐字稿路径。
echo "- 本地逐字稿：\`$RUN_DIR/$TXT_FILENAME\`"
# 输出分段目录。
echo "- 分段目录：\`$SEGMENT_DIR\`"
