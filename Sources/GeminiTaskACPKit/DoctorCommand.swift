import Foundation

enum DoctorCommand {
    static func run(_ arguments: [String]) -> Int32 {
        let json = arguments.contains("--json")
        let report = LiveGeminiAXDriver().health()
        if json {
            guard let data = try? JSONSerialization.data(
                withJSONObject: report.jsonObject(),
                options: [.prettyPrinted, .withoutEscapingSlashes]
            ) else {
                FileHandle.standardError.write(Data("\(Product.name): doctor 无法编码\n".utf8))
                return 1
            }
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            FileHandle.standardOutput.write(Data((report.text() + "\n").utf8))
        }
        return 0
    }
}
