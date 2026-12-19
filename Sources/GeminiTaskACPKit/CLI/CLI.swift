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
        case "probe-ax":
            return ProbeCommand.run(Array(args.dropFirst()))
        case "doctor":
            return DoctorCommand.run(Array(args.dropFirst()))
        default:
            StderrLog.write("未知命令 \(args[0])。\(usage)", prefixed: false)
            return 2
        }
    }
}

private let usage = "用法: \(Product.name) [acp|--mock|doctor|probe-ax|--version]"

private let helpText = """
\(usage)

\(Product.name)
\(Product.name) acp [--mock]
  启动 ACP v1 stdio 服务。无参数时同样启动。--mock 不碰 Gemini，供协议测试使用。
\(Product.name) --version
  输出 \(Product.cliVersionLine)。
\(Product.name) doctor [--json]
  检查辅助功能、Gemini.app、账号、ChatInfo2.store、已授权目录和当前模型。
\(Product.name) probe-ax [--json] [--full] [--outline] [--copy] [--copy-rich] [--watch] [--samples N] [--interval-ms 250]

probe-ax 读取当前 Gemini 窗口里最新一条助手正文，并把它的侧栏 AXIdentifier
和 ChatInfo2.store 的 ZCHATUUID、ZROBINCONVERSATIONID 对一下。

默认只读，不新建会话，不点「文件夹」，也不抬升窗口。
--copy 会按最新一条的 Copy response，读完立刻把原来的剪贴板放回去。
--copy-rich 改按当前窗口里代码最多的那一条 Copy response，用来核对围栏和缩进。
--watch 按间隔重复采样，用来看流式前缀差分。没有 --samples 时采 8 次。

退出码: 0 读到了窗口，2 参数错误，10 没有辅助功能权限，11 Gemini 没开或没有主窗口。

"""
