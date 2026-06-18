#!/bin/bash
# 说明：shebang 必须放在文件第一行，否则系统无法正确识别用 bash 执行该脚本。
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
# 开启 bash 安全模式，让脚本在错误发生时尽早停止，避免继续使用错误结果。
set -euo pipefail

########################################
# 0. 加载独立 env 文件
########################################
# 指定保存 OpenAI 和 Obsidian API Key 的独立环境变量文件路径。
ENV_FILE="$HOME/.env.video2note"
# 判断独立 env 文件是否存在，存在时才加载，避免 source 一个不存在的文件导致报错。
if [ -f "$ENV_FILE" ]; then
  # 临时开启自动导出变量，让 env 文件里的变量可以被后续子进程继承。
  set -a
  # 读取 env 文件，把 OPENAI_API_KEY、OBSIDIAN_API_KEY 等变量加载到当前 shell。
  source "$ENV_FILE"
  # 关闭自动导出变量，避免后续普通变量也被意外导出到子进程。
  set +a
# 结束 env 文件存在性判断。
fi

# 强制检查 OPENAI_API_KEY 是否已设置，未设置时立即输出提示并退出。
: "${OPENAI_API_KEY:?未设置 OPENAI_API_KEY}"
# 强制检查 OBSIDIAN_API_KEY 是否已设置，未设置时立即输出提示并退出。
: "${OBSIDIAN_API_KEY:?未设置 OBSIDIAN_API_KEY}"

########################################
# 1. 从剪贴板识别输入源（网络链接 / 本地视频路径）
########################################
# 读取 macOS 剪贴板内容，作为视频链接或本地文件路径的输入来源。
CLIPBOARD_CONTENT="$(pbpaste)"
# 把剪贴板里的回车符统一转换成换行符，便于后续 grep 和 sed 处理多行文本。
CLIPBOARD_NORMALIZED="$(echo "$CLIPBOARD_CONTENT" | tr '\r' '\n')"

# 初始化输入来源类型，后续会被设置为 remote 或 local。
SOURCE_KIND=""
# 初始化网络视频 URL 变量，避免 set -u 模式下访问未定义变量。
VIDEO_URL=""
# 初始化本地视频路径变量，避免 set -u 模式下访问未定义变量。
LOCAL_VIDEO_PATH=""
# 初始化写入笔记时记录的来源引用，远程源用 URL，本地源用 file:// 路径。
SOURCE_REF=""

# 从剪贴板内容中提取第一个 http 或 https 链接；没有匹配时用 true 避免 grep 失败导致脚本退出。
VIDEO_URL="$(echo "$CLIPBOARD_NORMALIZED" | grep -Eo 'https?://[^[:space:]]+' | head -n1 || true)"

# 判断是否识别到了网络视频链接。
if [ -n "$VIDEO_URL" ]; then
  # 把输入来源标记为远程链接。
  SOURCE_KIND="remote"
  # 把来源引用设置为识别到的视频链接，后续写入 Obsidian frontmatter。
  SOURCE_REF="$VIDEO_URL"
# 结束网络链接识别分支。
fi

# 如果还没有识别到输入来源，则继续尝试按本地文件路径处理剪贴板内容。
if [ -z "$SOURCE_KIND" ]; then
  # 从剪贴板中提取第一个 file:// URL；没有匹配时返回空字符串而不退出脚本。
  FILE_URL="$(echo "$CLIPBOARD_NORMALIZED" | grep -Eo 'file://[^[:space:]]+' | head -n1 || true)"

  # 判断剪贴板中是否包含 file:// 形式的本地文件 URL。
  if [ -n "$FILE_URL" ]; then
    # 去掉 file:// 前缀，得到更接近系统路径的字符串。
    LOCAL_VIDEO_PATH="${FILE_URL#file://}"
    # 兼容 file://localhost/... 这种格式，把 localhost 前缀转成普通绝对路径。
    if [[ "$LOCAL_VIDEO_PATH" == localhost/* ]]; then
      # 删除 localhost/ 并在前面补回根目录斜杠。
      LOCAL_VIDEO_PATH="/${LOCAL_VIDEO_PATH#localhost/}"
    # 结束 localhost file URL 兼容处理。
    fi
    # 把 URL 中的加号转换为空格，兼容部分来源对空格的编码方式。
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH//+/ }"
    # 把 URL 百分号编码转换成真实字符，例如 %20 转成空格。
    LOCAL_VIDEO_PATH="$(printf '%b' "${LOCAL_VIDEO_PATH//%/\\x}")"
  # 如果不是 file:// URL，则把剪贴板第一行非空内容当作可能的本地路径。
  else
    # 提取第一行非空文本，并去掉首尾空白，作为候选本地文件路径。
    LOCAL_VIDEO_PATH="$(echo "$CLIPBOARD_NORMALIZED" | sed -n '/[^[:space:]]/ { s/^[[:space:]]*//; s/[[:space:]]*$//; p; q; }')"
  # 结束本地路径候选值提取。
  fi

  # 判断候选路径是否被双引号包住，例如 "/path/to/video.mp4"。
  if [[ "$LOCAL_VIDEO_PATH" == \"*\" ]]; then
    # 去掉候选路径开头的双引号。
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH#\"}"
    # 去掉候选路径结尾的双引号。
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH%\"}"
  # 结束双引号清理。
  fi
  # 判断候选路径是否被单引号包住，例如 '/path/to/video.mp4'。
  if [[ "$LOCAL_VIDEO_PATH" == \'*\' ]]; then
    # 去掉候选路径开头的单引号。
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH#\'}"
    # 去掉候选路径结尾的单引号。
    LOCAL_VIDEO_PATH="${LOCAL_VIDEO_PATH%\'}"
  # 结束单引号清理。
  fi
  # 判断候选路径是否使用 ~/ 代表当前用户家目录。
  if [[ "$LOCAL_VIDEO_PATH" == "~/"* ]]; then
    # 把 ~/ 展开成真实的 HOME 路径，避免后续 -f 判断找不到文件。
    LOCAL_VIDEO_PATH="$HOME/${LOCAL_VIDEO_PATH#~/}"
  # 结束家目录路径展开。
  fi

  # 判断候选本地路径非空且文件真实存在。
  if [ -n "$LOCAL_VIDEO_PATH" ] && [ -f "$LOCAL_VIDEO_PATH" ]; then
    # 把输入来源标记为本地文件。
    SOURCE_KIND="local"
    # 用 file:// 形式记录本地文件来源，方便写入笔记元数据。
    SOURCE_REF="file://${LOCAL_VIDEO_PATH}"
  # 结束本地文件有效性判断。
  fi
# 结束本地输入识别流程。
fi

# 如果远程 URL 和本地文件都没识别到，则输出诊断信息并退出。
if [ -z "$SOURCE_KIND" ]; then
  # 输出 Raycast/终端可读的错误标题。
  echo "## ❌ 未识别到可用输入（网络链接或本地视频路径）"
  # 输出空行，让提示内容排版更清楚。
  echo
  # 提示下面会打印原始剪贴板内容，便于排查输入问题。
  echo "剪贴板内容："
  # 输出 Markdown 代码块开始标记，避免剪贴板内容破坏显示格式。
  echo '```'
  # 输出原始剪贴板内容。
  echo "$CLIPBOARD_CONTENT"
  # 输出 Markdown 代码块结束标记。
  echo '```'
  # 以失败状态退出脚本。
  exit 1
# 结束输入识别失败处理。
fi

# 输出脚本主标题，提示用户开始执行视频转录流程。
echo "## 🎧 视频转录到 Obsidian"
# 输出空行，优化 Raycast/终端中的排版。
echo
# 判断当前输入来源是否为远程链接。
if [ "$SOURCE_KIND" = "remote" ]; then
  # 输出识别到的网络链接。
  echo "- 网络链接：\`$VIDEO_URL\`"
# 如果不是远程链接，则说明是本地视频文件。
else
  # 输出识别到的本地视频路径。
  echo "- 本地视频：\`$LOCAL_VIDEO_PATH\`"
# 结束输入来源展示分支。
fi
# 输出空行，隔开下一段日志。
echo

########################################
# 2. 基础配置
########################################
# 设置所有运行中间文件的根目录。
WORKDIR="$HOME/Video2Note/work"
# 设置 Obsidian Local REST API 的本地 HTTPS 地址。
OBSIDIAN_BASE_URL="https://127.0.0.1:27124"
# 生成本次运行时间戳，用于区分输出文件和运行目录。
RUN_TS="$(date +"%y%m%d%H%M%S")"

# 确保中间文件根目录存在，不存在则自动创建。
mkdir -p "$WORKDIR"

########################################
# 3. 获取视频标题
########################################
# 输出当前步骤标题，提示正在获取视频标题。
echo "### 0) 获取视频标题..."
# 判断输入来源是否为远程视频链接。
if [ "$SOURCE_KIND" = "remote" ]; then
  # 使用 yt-dlp 获取远程视频标题；失败时返回空字符串，不中断脚本。
  VIDEO_TITLE="$(yt-dlp --print title "$VIDEO_URL" | head -n1 || true)"
# 如果是本地视频，则从文件名推断标题。
else
  # 提取本地视频路径中的文件名部分。
  VIDEO_TITLE="$(basename "$LOCAL_VIDEO_PATH")"
  # 去掉文件扩展名，保留更适合作为标题的主体名称。
  VIDEO_TITLE="${VIDEO_TITLE%.*}"
# 结束视频标题获取分支。
fi
# 如果标题为空，则使用默认标题，避免后续目录名为空。
VIDEO_TITLE="${VIDEO_TITLE:-未命名视频}"
# 输出最终采用的视频标题。
echo "视频标题：$VIDEO_TITLE"
# 输出空行，隔开下一段日志。
echo

# 清理标题中的换行、斜杠、冒号和多余空白，把它转换成安全的目录名片段。
RUN_TITLE_SAFE="$(echo "$VIDEO_TITLE" | tr '\r\n' '  ' | sed -E 's/[\/:]/_/g; s/[[:space:]]+/_/g; s/^_+//; s/_+$//')"
# 如果清理后的标题为空，则使用 untitled 作为目录名兜底。
RUN_TITLE_SAFE="${RUN_TITLE_SAFE:-untitled}"

# 组合本次运行的专属目录，包含时间戳和安全标题。
RUN_DIR="$WORKDIR/${RUN_TS}_${RUN_TITLE_SAFE}"
# 设置原始音频文件名，使用时间戳避免和其他运行冲突。
RAW_AUDIO_FILE="${RUN_TS}.mp3"
# 设置压缩后音频文件名。
COMPRESSED_AUDIO="${RUN_TS}.compressed.mp3"
# 设置 Whisper 总输出文件名变量，保留给调试或兼容旧逻辑使用。
WHISPER_OUT_FILE="${RUN_TS}.whisper.out.txt"
# 设置 Whisper curl 错误日志文件名变量，保留给调试或兼容旧逻辑使用。
WHISPER_CURL_ERR_FILE="${RUN_TS}.whisper.curl.err.txt"
# 设置 ChatGPT 总结响应 JSON 文件名。
CHAT_OUT_FILE="${RUN_TS}.chat.out.json"
# 设置 ChatGPT curl 错误日志文件名。
CHAT_CURL_ERR_FILE="${RUN_TS}.chat.curl.err.txt"
# 设置 Obsidian 写入响应文件名。
OBSIDIAN_OUT_FILE="${RUN_TS}.obsidian.out.txt"
# 设置转写接口上传文件大小上限，略低于 25 MB，给 multipart 请求留余量。
MAX_TRANSCRIBE_BYTES=24900000

# 单段最长控制在 1200 秒，低于 1400 秒限制，留出安全余量。
# 设置每个音频分段的最大时长，避免超过模型单段音频处理限制。
MAX_SEGMENT_SECONDS=1200

# 创建本次运行的专属中间文件目录。
mkdir -p "$RUN_DIR"
# 进入本次运行目录，让后续生成的文件都集中在这个目录下。
cd "$RUN_DIR"

# 输出本次中间文件所在目录，方便用户排查和查看结果。
echo "中间文件目录：$RUN_DIR"
# 输出空行，隔开下一段日志。
echo

########################################
# 4. 获取音频
########################################
# 判断输入来源是否为远程视频。
if [ "$SOURCE_KIND" = "remote" ]; then
  # 输出远程下载音频步骤标题。
  echo "### 1) 下载音频（yt-dlp → mp3）..."
  # 把后续统一使用的音频文件变量指向原始 mp3 文件名。
  AUDIO_FILE="$RAW_AUDIO_FILE"
  # 使用 yt-dlp 下载视频音频并转换为最高质量 mp3，输出文件名由时间戳决定。
  yt-dlp -x --audio-format mp3 --audio-quality 0 -o "${RUN_TS}.%(ext)s" "$VIDEO_URL"
# 如果输入来源是本地视频，则直接从本地文件提取音频。
else
  # 输出本地视频提取音频步骤标题。
  echo "### 1) 提取本地视频音频（ffmpeg → mp3）..."
  # 把后续统一使用的音频文件变量指向原始 mp3 文件名。
  AUDIO_FILE="$RAW_AUDIO_FILE"
  # 使用 ffmpeg 从本地视频中提取音频，忽略视频轨并编码为高质量 mp3。
  ffmpeg -y -i "$LOCAL_VIDEO_PATH" -vn -c:a libmp3lame -q:a 0 "$AUDIO_FILE"
# 结束远程下载或本地提取音频分支。
fi

# 检查音频文件变量是否为空，避免后续压缩步骤没有输入。
if [ -z "$AUDIO_FILE" ]; then
  # 输出未找到音频文件的错误提示。
  echo "❌ 未找到 mp3 文件"
  # 以失败状态退出脚本。
  exit 1
# 结束音频文件变量检查。
fi

# 输出当前将要使用的音频文件名。
echo "音频文件：$AUDIO_FILE"
# 输出空行，隔开下一段日志。
echo

########################################
# 5. 压缩音频
########################################
# 输出压缩音频步骤标题。
echo "### 1.1) 压缩音频（mp3 / mono / 自适应码率）..."
# 初始化压缩后音频大小变量，后续循环中会写入实际字节数。
COMPRESSED_AUDIO_SIZE_BYTES=""
# 初始化最终采用的压缩码率变量，成功压缩到大小限制内时会写入。
COMPRESSED_AUDIO_BITRATE=""

# 依次尝试多个码率，从较高音质到较小体积逐步降低。
for BITRATE in 48k 32k 24k 16k; do
  # 输出当前尝试的压缩码率，便于观察压缩过程。
  echo "尝试压缩码率：$BITRATE"
  # 使用 ffmpeg 压缩音频为单声道、16k 采样率，并移除元数据以减小体积。
  ffmpeg -y -i "$AUDIO_FILE" -vn -map_metadata -1 -id3v2_version 3 -ac 1 -ar 16000 -b:a "$BITRATE" -c:a libmp3lame "$COMPRESSED_AUDIO"

  # 检查压缩文件是否生成，未生成则立即输出错误并退出。
  [ -f "$COMPRESSED_AUDIO" ] || { echo "❌ 音频压缩失败"; exit 1; }

  # 读取压缩后音频文件的字节数，并去掉 wc 输出中的空白字符。
  COMPRESSED_AUDIO_SIZE_BYTES="$(wc -c < "$COMPRESSED_AUDIO" | tr -d '[:space:]')"
  # 判断压缩后的音频大小是否低于转写接口上传限制。
  if [ "$COMPRESSED_AUDIO_SIZE_BYTES" -lt "$MAX_TRANSCRIBE_BYTES" ]; then
    # 记录成功满足大小限制的码率。
    COMPRESSED_AUDIO_BITRATE="$BITRATE"
    # 找到合适码率后跳出循环，不再继续降低音质。
    break
  # 结束大小限制判断。
  fi
# 结束码率尝试循环。
done

# 判断是否成功找到可用码率。
if [ -z "$COMPRESSED_AUDIO_BITRATE" ]; then
  # 输出压缩后仍超限的错误提示。
  echo "❌ 压缩后音频仍超过转写接口大小限制"
  # 输出压缩音频文件路径，方便手动排查。
  echo "音频文件：$RUN_DIR/$COMPRESSED_AUDIO"
  # 输出最终压缩文件大小。
  echo "音频大小（bytes）：$COMPRESSED_AUDIO_SIZE_BYTES"
  # 输出接口大小限制说明。
  echo "当前 OpenAI 转写接口要求上传文件小于 25 MB。"
  # 以失败状态退出脚本。
  exit 1
# 结束压缩码率可用性判断。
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
# 5.2 读取音频时长
########################################
# 输出检查音频时长步骤标题。
echo "### 1.2) 检查音频时长..."
# 使用 ffprobe 读取压缩音频时长；失败时返回空值，交给后续校验处理。
AUDIO_DURATION_RAW="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$COMPRESSED_AUDIO" || true)"

# 把音频时长四舍五入为整数秒；解析失败时兜底为 0。
AUDIO_DURATION_SECONDS="$(printf '%.0f' "${AUDIO_DURATION_RAW:-0}" 2>/dev/null || echo 0)"

# 判断音频时长是否读取成功。
if [ "$AUDIO_DURATION_SECONDS" -le 0 ]; then
  # 输出无法读取音频时长的错误提示。
  echo "❌ 无法读取音频时长"
  # 以失败状态退出脚本。
  exit 1
# 结束音频时长有效性判断。
fi

# 输出音频总时长。
echo "音频时长：${AUDIO_DURATION_SECONDS} 秒"
# 输出空行，隔开下一段日志。
echo

########################################
# 5.3 切分音频（避免超过模型单段时长限制）
########################################
# 输出切分音频步骤标题。
echo "### 1.3) 切分音频..."

# 设置分段音频输出目录。
SEGMENT_DIR="$RUN_DIR/segments"
# 创建分段音频目录。
mkdir -p "$SEGMENT_DIR"

# 初始化分段文件数组，后续会填入所有 segment_*.mp3 文件路径。
SEGMENT_FILES=()

# 判断音频总时长是否小于等于单段最大时长。
if [ "$AUDIO_DURATION_SECONDS" -le "$MAX_SEGMENT_SECONDS" ]; then
  # 输出无需切分的提示。
  echo "音频时长未超过 ${MAX_SEGMENT_SECONDS} 秒，无需切分"
  # 复制压缩音频为标准分段文件名，统一后续多段处理逻辑。
  cp "$COMPRESSED_AUDIO" "$SEGMENT_DIR/segment_000.mp3"
# 如果音频超过单段最大时长，则使用 ffmpeg 分段。
else
  # 输出开始切分的提示。
  echo "音频超过 ${MAX_SEGMENT_SECONDS} 秒，开始切分"
  # 按固定时长切分音频，并保持原编码复制以减少重新编码耗时。
  ffmpeg -y -i "$COMPRESSED_AUDIO" -f segment -segment_time "$MAX_SEGMENT_SECONDS" -c copy "$SEGMENT_DIR/segment_%03d.mp3"
# 结束是否切分音频的判断。
fi

# 遍历分段目录中的所有 segment_*.mp3 文件，使用 print0/read -d 兼容带空格的路径。
while IFS= read -r -d '' file; do
  # 把当前找到的分段文件路径追加到数组中。
  SEGMENT_FILES+=("$file")
# 使用 find 找到分段文件并按名称排序，进程替换把结果送入 while 循环。
done < <(find "$SEGMENT_DIR" -maxdepth 1 -type f -name 'segment_*.mp3' -print0 | sort -z)

# 检查是否至少生成了一个分段文件。
if [ "${#SEGMENT_FILES[@]}" -eq 0 ]; then
  # 输出切分失败提示。
  echo "❌ 切分失败，未生成任何分段文件"
  # 以失败状态退出脚本。
  exit 1
# 结束分段文件数量检查。
fi

# 输出切分完成后的分段数量。
echo "切分完成，共 ${#SEGMENT_FILES[@]} 段"
# 遍历每个分段文件，用于打印每段时长。
for seg in "${SEGMENT_FILES[@]}"; do
  # 使用 ffprobe 读取当前分段时长；失败时返回空值。
  SEG_DUR_RAW="$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$seg" || true)"
  # 把当前分段时长转换为整数秒；失败时兜底为 0。
  SEG_DUR_SEC="$(printf '%.0f' "${SEG_DUR_RAW:-0}" 2>/dev/null || echo 0)"
  # 输出当前分段文件名和时长。
  echo "- $(basename "$seg") : ${SEG_DUR_SEC} 秒"
# 结束分段时长打印循环。
done
# 输出空行，隔开下一段日志。
echo

########################################
# 6. 转写（多段）
########################################
# 输出分段转写步骤标题。
echo "### 2) 转写（分段）..."

# 初始化完整逐字稿文本，后续会逐段拼接。
ALL_TEXT=""
# 初始化当前分段序号，从 0 开始，在循环中先加 1。
SEG_INDEX=0
# 记录总分段数，用于显示进度。
TOTAL_SEGMENTS="${#SEGMENT_FILES[@]}"

# 遍历所有音频分段，逐个调用 Whisper 转写接口。
for SEG in "${SEGMENT_FILES[@]}"; do
  # 当前分段序号加 1。
  SEG_INDEX=$((SEG_INDEX + 1))
  # 提取当前分段文件名，不包含目录路径。
  SEG_BASENAME="$(basename "$SEG")"
  # 设置当前分段 Whisper 响应 JSON 文件路径。
  SEG_OUT_FILE="$RUN_DIR/${SEG_BASENAME}.whisper.json"
  # 设置当前分段 Whisper curl 错误日志文件路径。
  SEG_ERR_FILE="$RUN_DIR/${SEG_BASENAME}.whisper.err.txt"

  # 输出当前转写进度。
  echo "[$SEG_INDEX/$TOTAL_SEGMENTS] 正在转写：$SEG_BASENAME"

  # 初始化 Whisper curl 退出码为 0，后续只有 curl 失败时才会改写。
  WHISPER_CURL_EXIT_CODE=0
  # 调用 OpenAI 音频转写接口，把 HTTP 状态码保存到变量，响应体写入 SEG_OUT_FILE，curl 错误写入 SEG_ERR_FILE。
  WHISPER_HTTP_CODE="$(curl -sS --http1.1 --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 2 --retry-all-errors -w "%{http_code}" -o "$SEG_OUT_FILE" -X POST "https://api.openai.com/v1/audio/transcriptions" -H "Authorization: Bearer $OPENAI_API_KEY" -F "file=@${SEG};type=audio/mpeg" -F "model=gpt-4o-transcribe" -F "chunking_strategy=auto" -F "response_format=json" 2> "$SEG_ERR_FILE")" || WHISPER_CURL_EXIT_CODE=$?

  # 判断 curl 本身是否失败，例如网络断开、TLS 错误或连接超时。
  if [ "$WHISPER_CURL_EXIT_CODE" -ne 0 ]; then
    # 输出 Whisper 网络层调用失败提示。
    echo "❌ Whisper 调用失败（网络或 TLS 错误）：$SEG_BASENAME"
    # 输出 curl 退出码，方便定位错误类型。
    echo "curl 退出码：$WHISPER_CURL_EXIT_CODE"
    # 输出错误日志路径。
    echo "错误日志：$SEG_ERR_FILE"
    # 如果错误日志文件非空，则打印其内容。
    if [ -s "$SEG_ERR_FILE" ]; then
      # 打印 curl 错误日志内容。
      cat "$SEG_ERR_FILE"
    # 结束错误日志非空判断。
    fi
    # 以失败状态退出脚本。
    exit 1
  # 结束 curl 退出码判断。
  fi

  # Whisper 调用成功后删除空的或已不需要的 curl 错误日志文件。
  rm -f "$SEG_ERR_FILE"

  # 判断 Whisper API 返回的 HTTP 状态码是否为成功状态 200。
  if [ "$WHISPER_HTTP_CODE" != "200" ]; then
    # 尝试从错误响应 JSON 中读取 error.code。
    SEG_ERROR_CODE="$(jq -r '.error.code // empty' "$SEG_OUT_FILE" 2>/dev/null || true)"
    # 尝试从错误响应 JSON 中读取 error.message。
    SEG_ERROR_MSG="$(jq -r '.error.message // empty' "$SEG_OUT_FILE" 2>/dev/null || true)"

    # 输出 Whisper HTTP 层调用失败提示。
    echo "❌ Whisper 调用失败（HTTP $WHISPER_HTTP_CODE）：$SEG_BASENAME"
    # 特别识别账号停用错误，给出更明确的处理方向。
    if [ "$WHISPER_HTTP_CODE" = "401" ] && [ "$SEG_ERROR_CODE" = "account_deactivated" ]; then
      # 提示检测到 OpenAI 账号停用。
      echo "检测到 OpenAI 账号已停用（account_deactivated）。"
      # 提醒检查当前使用的 OpenAI API Key。
      echo "请检查 OPENAI_API_KEY。"
    # 结束账号停用错误判断。
    fi

    # 判断错误响应里是否有可读的错误消息。
    if [ -n "$SEG_ERROR_MSG" ]; then
      # 输出 API 返回的错误消息。
      echo "$SEG_ERROR_MSG"
    # 如果没有解析到错误消息，则打印完整响应体。
    else
      # 打印 Whisper 响应文件内容，便于人工排查。
      cat "$SEG_OUT_FILE"
    # 结束错误消息输出分支。
    fi
    # 以失败状态退出脚本。
    exit 1
  # 结束 Whisper HTTP 状态码判断。
  fi

  # 校验 Whisper 响应文件是否为合法 JSON。
  if ! jq -e . "$SEG_OUT_FILE" >/dev/null 2>&1; then
    # 输出 Whisper 返回格式错误提示。
    echo "❌ Whisper 返回内容不是合法 JSON：$SEG_BASENAME"
    # 打印原始响应内容，便于查看是不是 HTML、空响应或错误文本。
    cat "$SEG_OUT_FILE"
    # 以失败状态退出脚本。
    exit 1
  # 结束 Whisper JSON 合法性校验。
  fi

  # 从 Whisper JSON 响应中提取 text 字段作为当前分段逐字稿。
  TEXT_PART="$(jq -r '.text // empty' "$SEG_OUT_FILE")"

  # 判断当前分段转写文本是否为空。
  if [ -z "$TEXT_PART" ]; then
    # 输出当前分段返回为空的错误提示。
    echo "❌ Whisper 返回为空：$SEG_BASENAME"
    # 以失败状态退出脚本。
    exit 1
  # 结束分段转写文本非空校验。
  fi

  # 判断完整逐字稿是否还是空字符串。
  if [ -z "$ALL_TEXT" ]; then
    # 第一段文本直接赋值，避免开头多出空行。
    ALL_TEXT="$TEXT_PART"
  # 如果已经有前面的文本，则在段落之间追加两个换行。
  else
    # 把当前分段文本追加到完整逐字稿后面，并用空行隔开。
    ALL_TEXT="${ALL_TEXT}"$'\n\n'"$TEXT_PART"
  # 结束逐字稿拼接分支。
  fi

  # 删除当前分段 Whisper 响应文件，保留工作目录更清爽。
  rm -f "$SEG_OUT_FILE"
# 结束分段转写循环。
done

# 把拼接完成的所有分段文本赋值给最终逐字稿变量。
TEXT="$ALL_TEXT"

# 校验最终逐字稿非空，否则输出错误并退出。
[ -n "$TEXT" ] || { echo "❌ 全部分段转写后结果为空"; exit 1; }

# 输出转写完成提示和文本长度。
echo "全部转写完成，文本长度：${#TEXT}"
# 输出空行，隔开下一段日志。
echo

########################################
# 7. 保存逐字稿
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
# 8. ChatGPT 总结（heredoc + jq 安全版）
########################################
# 输出 ChatGPT 总结步骤标题。
echo "### 3) ChatGPT 总结..."

# 使用 heredoc 定义总结提示词；单引号 EOF 表示不展开其中的变量。
PROMPT=$(cat <<'EOF'
以下是一个音视频的逐字稿，可能有识别不准的字,请你以 Markdown 格式完成总结,标题最高使用二级标题（##），二级标题可出现多次；回复内容中不需要再赘述格式要求.
EOF
)

# 使用 jq 安全构造 Chat Completions 请求 JSON，避免手写字符串时被引号或换行破坏。
CHAT_JSON=$(jq -n --arg prompt "$PROMPT" --arg text "$TEXT" '{ model: "gpt-5.4", messages: [ { "role": "system", "content": "你是一个专业的知识整理助手。" }, { "role": "user", "content": ($prompt + "\n\n" + $text) } ] }')

# 初始化 ChatGPT curl 退出码为 0，后续只有 curl 失败时才会改写。
CHAT_CURL_EXIT_CODE=0
# 调用 OpenAI Chat Completions 接口，把请求 JSON 从标准输入传给 curl，响应体写入文件，HTTP 状态码写入变量。
CHAT_HTTP_CODE="$(echo "$CHAT_JSON" | curl -sS --http1.1 --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 2 --retry-all-errors -w "%{http_code}" -o "$CHAT_OUT_FILE" https://api.openai.com/v1/chat/completions -H "Authorization: Bearer $OPENAI_API_KEY" -H "Content-Type: application/json" -d @- 2> "$CHAT_CURL_ERR_FILE")" || CHAT_CURL_EXIT_CODE=$?

# 判断 ChatGPT curl 本身是否失败，例如网络断开、DNS 问题或连接超时。
if [ "$CHAT_CURL_EXIT_CODE" -ne 0 ]; then
  # 输出 ChatGPT 网络层调用失败提示。
  echo "❌ ChatGPT 总结调用失败（网络或连接错误）"
  # 输出 curl 退出码，方便定位错误类型。
  echo "curl 退出码：$CHAT_CURL_EXIT_CODE"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 输出错误日志路径。
  echo "错误日志：$RUN_DIR/$CHAT_CURL_ERR_FILE"
  # 判断 curl 错误日志是否非空。
  if [ -s "$CHAT_CURL_ERR_FILE" ]; then
    # 打印 curl 错误日志内容。
    cat "$CHAT_CURL_ERR_FILE"
  # 结束 curl 错误日志判断。
  fi
  # 判断响应文件是否非空。
  if [ -s "$CHAT_OUT_FILE" ]; then
    # 输出返回内容标题。
    echo "返回内容："
    # 打印 ChatGPT 响应文件内容。
    cat "$CHAT_OUT_FILE"
  # 结束响应文件非空判断。
  fi
  # 以失败状态退出脚本。
  exit 1
# 结束 ChatGPT curl 退出码判断。
fi

# ChatGPT 调用成功后删除 curl 错误日志文件。
rm -f "$CHAT_CURL_ERR_FILE"

# 判断 HTTP 状态码是否为 000，通常表示 curl 没能建立有效 HTTP 连接。
if [ "$CHAT_HTTP_CODE" = "000" ]; then
  # 输出 HTTP 000 的连接失败提示。
  echo "❌ ChatGPT 总结调用失败（HTTP 000，通常表示连接失败）"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 判断响应文件是否非空。
  if [ -s "$CHAT_OUT_FILE" ]; then
    # 输出返回内容标题。
    echo "返回内容："
    # 打印 ChatGPT 响应文件内容。
    cat "$CHAT_OUT_FILE"
  # 结束响应文件非空判断。
  fi
  # 以失败状态退出脚本。
  exit 1
# 结束 HTTP 000 判断。
fi

# 判断 ChatGPT API 返回的 HTTP 状态码是否为成功状态 200。
if [ "$CHAT_HTTP_CODE" != "200" ]; then
  # 尝试从错误响应 JSON 中读取 error.code。
  CHAT_ERROR_CODE="$(jq -r '.error.code // empty' "$CHAT_OUT_FILE" 2>/dev/null || true)"
  # 尝试从错误响应 JSON 中读取 error.message。
  CHAT_ERROR_MSG="$(jq -r '.error.message // empty' "$CHAT_OUT_FILE" 2>/dev/null || true)"

  # 输出 ChatGPT HTTP 层调用失败提示。
  echo "❌ ChatGPT 总结调用失败（HTTP $CHAT_HTTP_CODE）"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"

  # 特别识别账号停用错误，给出更明确的处理方向。
  if [ "$CHAT_HTTP_CODE" = "401" ] && [ "$CHAT_ERROR_CODE" = "account_deactivated" ]; then
    # 提示检测到 OpenAI 账号停用。
    echo "检测到 OpenAI 账号已停用（account_deactivated）。"
    # 提醒用户去 env 文件中更新可用的 API Key。
    echo "请登录 OpenAI 控制台检查账号状态，并在 $HOME/.env.video2note 中更新可用的 OPENAI_API_KEY。"
  # 结束账号停用错误判断。
  fi

  # 判断错误代码是否非空。
  if [ -n "$CHAT_ERROR_CODE" ]; then
    # 输出 API 返回的错误代码。
    echo "error.code: $CHAT_ERROR_CODE"
  # 结束错误代码输出判断。
  fi
  # 判断错误消息是否非空。
  if [ -n "$CHAT_ERROR_MSG" ]; then
    # 输出 API 返回的错误消息。
    echo "$CHAT_ERROR_MSG"
  # 如果没有解析到错误消息，则打印完整响应体。
  else
    # 打印 ChatGPT 响应文件内容，便于人工排查。
    cat "$CHAT_OUT_FILE"
  # 结束错误消息输出分支。
  fi
  # 以失败状态退出脚本。
  exit 1
# 结束 ChatGPT HTTP 状态码判断。
fi

# 校验 ChatGPT 响应文件是否为合法 JSON。
if ! jq -e . "$CHAT_OUT_FILE" >/dev/null 2>&1; then
  # 输出 ChatGPT 返回格式错误提示。
  echo "❌ ChatGPT 总结失败：返回内容不是合法 JSON"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 打印原始响应内容，便于查看是不是 HTML、空响应或错误文本。
  cat "$CHAT_OUT_FILE"
  # 以失败状态退出脚本。
  exit 1
# 结束 ChatGPT JSON 合法性校验。
fi

# 从 ChatGPT 响应 JSON 中提取总结正文。
SUMMARY="$(jq -r '.choices[0].message.content // empty' "$CHAT_OUT_FILE")"
# 校验总结正文非空且不是字符串 null，否则输出响应内容并退出。
[ -n "$SUMMARY" ] && [ "$SUMMARY" != "null" ] || {
  # 输出缺少总结正文的错误提示。
  echo "❌ ChatGPT 总结失败：返回内容中没有 choices[0].message.content"
  # 输出响应文件路径。
  echo "响应文件：$RUN_DIR/$CHAT_OUT_FILE"
  # 打印完整响应内容，便于排查接口返回结构。
  cat "$CHAT_OUT_FILE"
  # 以失败状态退出脚本。
  exit 1
# 结束总结正文非空校验块。
}

# 删除 ChatGPT 响应 JSON 文件，保留工作目录更清爽。
rm -f "$CHAT_OUT_FILE"

########################################
# 9. 组装 Obsidian 笔记（根目录）
########################################
# 生成适合写入笔记 frontmatter 的可读创建时间。
TIMESTAMP_HUMAN="$(date +"%Y-%m-%d %H:%M:%S")"
# 生成笔记文件名使用的时间戳。
TS_NOTE="$(date +"%y%m%d%H%M%S")"
# 生成 Obsidian Vault 根目录下的笔记路径。
NOTE_PATH="${TS_NOTE}.md"

# 使用 heredoc 组装最终写入 Obsidian 的 Markdown 笔记内容。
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
# 输出写入 Obsidian 步骤标题。
echo "### 4) 写入 Obsidian..."

# 调用 Obsidian Local REST API，把 Markdown 内容通过 PUT 写入 Vault 根目录指定笔记文件。
OBSIDIAN_HTTP_CODE=$(echo "$NOTE_CONTENT" | curl -s -k -w "%{http_code}" -o "$OBSIDIAN_OUT_FILE" -X PUT "${OBSIDIAN_BASE_URL}/vault/${NOTE_PATH}" -H "Authorization: Bearer ${OBSIDIAN_API_KEY}" -H "Content-Type: text/markdown; charset=utf-8" --data-binary @-)

# 判断 Obsidian 写入是否成功；Local REST API 通常返回 200 或 204 表示成功。
if [[ "$OBSIDIAN_HTTP_CODE" != "200" && "$OBSIDIAN_HTTP_CODE" != "204" ]]; then
  # 输出 Obsidian 写入失败提示。
  echo "❌ Obsidian 写入失败"
  # 打印 Obsidian API 返回内容，便于排查认证、路径或服务状态问题。
  cat "$OBSIDIAN_OUT_FILE"
  # 以失败状态退出脚本。
  exit 1
# 结束 Obsidian HTTP 状态码判断。
fi

# 删除 Obsidian 写入响应文件，保留工作目录更清爽。
rm -f "$OBSIDIAN_OUT_FILE"

########################################
# 11. 成功提示
########################################
# 输出空行，让最终成功提示更醒目。
echo
# 输出完成标题。
echo "### ✅ 完成"
# 输出 Obsidian 笔记路径。
echo "- 笔记路径（Vault 根目录）：\`$NOTE_PATH\`"
# 输出本地中间文件目录。
echo "- 本地中间文件目录：\`$RUN_DIR\`"
# 输出本地逐字稿文件路径。
echo "- 本地逐字稿：\`$RUN_DIR/$TXT_FILENAME\`"
# 输出音频分段目录。
echo "- 分段目录：\`$SEGMENT_DIR\`"
