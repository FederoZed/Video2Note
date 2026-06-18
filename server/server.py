# 导入 FastAPI 应用类、依赖注入工具、请求头读取工具和用于返回 HTTP 错误的异常类
from fastapi import FastAPI, Depends, Header, HTTPException
# 导入 Pydantic 基类，用于定义请求体数据结构
from pydantic import BaseModel
# 导入 os 模块，用于读取和复制当前进程的环境变量
import os
# 导入 subprocess 模块，用于在 Python 中调用外部 shell 脚本
import subprocess

# 创建 FastAPI 应用实例，后续路由都会注册到这个对象上
app = FastAPI()

# 从环境变量读取接口访问密钥，避免把密码明文写进代码仓库
API_KEY = os.environ.get("UNI_PW")


# 定义 API Key 校验函数，FastAPI 会通过依赖注入自动读取 x-api-key 请求头
def check_key(x_api_key: str = Header(None)):
    # 如果服务端没有配置 UNI_PW，说明部署环境缺少必要密码配置
    if not API_KEY:
        # 返回 500 服务端配置错误，提醒维护者先设置环境变量
        raise HTTPException(status_code=500, detail="服务端未配置 UNI_PW")

    # 如果请求头里的 x-api-key 和服务端配置不一致，则拒绝访问
    if x_api_key != API_KEY:
        # 返回 401 未授权错误，避免未授权请求触发后续脚本执行
        raise HTTPException(status_code=401, detail="Unauthorized")


# 定义转写接口的请求体模型
class TranscribeRequest(BaseModel):
    # 声明请求体中必须包含 url 字段，并且类型为字符串
    url: str


# 注册 GET 根路径接口，用于健康检查或确认服务是否启动
@app.get("/")
# 定义健康检查处理函数
def health():
    # 返回服务正常运行的状态信息
    return {"status": "ok", "message": "Video2Obsidian server running"}


# 注册 POST 转写接口，客户端通过该路径提交视频 URL
@app.post("/transcribe")
# 定义转写接口处理函数，并自动解析请求体为 TranscribeRequest
def transcribe(req: TranscribeRequest, _: None = Depends(check_key)):
    # 校验 URL 是否以 http 或 https 开头，避免传入明显无效的地址
    if not req.url.startswith("http"):
        # URL 不合法时返回 400 客户端错误
        raise HTTPException(status_code=400, detail="url 必须以 http/https 开头")

    # 调用你现有的 shell 脚本（注意修改路径）
    # 指定实际执行的视频转笔记 shell 脚本路径
    script_path = "/Users/federo/Video2Note/video2note_remote_params.sh"

    # 捕获脚本调用过程中可能出现的异常，避免服务直接崩溃
    try:
        # 继承当前环境，确保 HOME、API Key 等变量在脚本中可用
        # 启动一个子进程执行 shell 脚本，并收集执行结果
        result = subprocess.run(
            # 使用 /bin/bash 运行脚本，同时把请求中的 URL 作为命令行参数传入
            ["/bin/bash", script_path, req.url],
            # 复制当前 Python 进程的环境变量给子进程使用
            env=os.environ.copy(),
            # 同时把 URL 写入脚本标准输入，兼容读取 stdin 的脚本实现
            input=req.url,
            # 捕获脚本的标准输出和标准错误，方便接口返回给调用方查看
            capture_output=True,
            # 将输入输出按文本字符串处理，而不是字节数据
            text=True,
            # 即使脚本返回非 0 状态码也不抛异常，由后面的返回值统一反馈
            check=False,
        )
    # 捕获执行子进程时发生的 Python 层异常
    except Exception as e:
        # 子进程启动或执行失败时返回 500 服务端错误
        raise HTTPException(status_code=500, detail=f"执行脚本失败: {e}")

    # 将脚本执行结果转换为 JSON 响应返回给客户端
    return {
        # 返回脚本退出码，0 通常表示成功，非 0 表示脚本执行失败或异常退出
        "returncode": result.returncode,
        # 返回脚本标准输出内容，通常包含正常执行日志或生成结果
        "stdout": result.stdout,
        # 返回脚本标准错误内容，通常包含错误日志或警告信息
        "stderr": result.stderr,
    }
