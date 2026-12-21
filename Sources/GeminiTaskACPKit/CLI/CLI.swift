import Foundation

public enum GeminiTaskACPCLI {
    public static func run(arguments: [String]) -> Int32 {
        if arguments.contains("--help") || arguments.contains("-h") {
            FileHandle.standardOutput.write(Data(helpText.utf8))
            return 0
        }
        let mock = arguments.contains("--mock")
        let args = arguments.filter { $0 != "--mock" }
        if args.isEmpty || args == ["acp"] {
            return AcpServer.run(mock: mock)
        }
        if args[0] == "--version" || args[0] == "-v" {
            FileHandle.standardOutput.write(Data((Product.cliVersionLine + "\n").utf8))
            return 0
        }
        switch args[0] {
        case "doctor":
            return DoctorCommand.run(Array(args.dropFirst()))
        case "probe-db":
            return ProbeDBCommand.run(Array(args.dropFirst()))
        case "gc-chats":
            return GCChatsCommand.run(Array(args.dropFirst()))
        default:
            StderrLog.write("未知命令 \(args[0])。\(usage)", prefixed: false)
            return 2
        }
    }
}

private let usage = "用法: \(Product.name) [acp|--mock|doctor|probe-db|gc-chats|--version]"

private let helpText = """
\(usage)

\(Product.name)
\(Product.name) acp [--mock]
  启动 ACP v1 stdio 服务。无参数时同样启动。--mock 不碰 Gemini，供协议测试使用。
\(Product.name) --version
  输出 \(Product.cliVersionLine)。
\(Product.name) doctor [--json] [--check-decrypt]
  检查辅助功能、Gemini.app、账号、ChatInfo2.store、已授权目录、当前模型与会话清理状态。
  默认不访问 Keychain。--check-decrypt 会读取密钥并解密最新一条助手消息，只输出元数据。
  退出码: 0 就绪（或未加 --check-decrypt），1 --check-decrypt 失败，2 参数错误。
\(Product.name) probe-db [--json] [--no-interaction] [--watch] [--samples N] [--interval-ms 250] [--chat <uuid>] [--pk <N>] [--dump-proto]
  只读采样 ChatInfo2.store 里最新助手行的解密元数据时间线，不输出正文。
  --pk 只检查指定 Z_PK；可配合 --dump-proto 输出该行的解密 protobuf 结构（必须带 --pk）。
  退出码: 0 成功，1 解密或数据库失败，2 参数错误。
\(Product.name) gc-chats [--apply] [--delegated-only|--all] [--older-than <seconds>] [--json]
  清理过期的空壳会话记录与孤儿 Gemini 对话。默认 dry-run（只预览不修改），默认仅清理空壳与显式标记的子任务对话。
  --older-than 默认取 GEMINI_TASK_ACP_GC_MIN_AGE（默认 3600 秒）。
  退出码: 0 成功，1 存在删除或读库失败，2 参数错误。

"""
