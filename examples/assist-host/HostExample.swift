import Foundation
import QuietDeskAssistSDK

@main
enum Example {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else {
            print("Usage: assist-host /path/to/QuietDeskAssist.app")
            return
        }
        let host = try AssistanceHost(application: URL(fileURLWithPath: CommandLine.arguments[1]))
        print(await host.present().rawValue)
        print("Use the QuietDesk panel to start or approve assistance. Enter status, present, or end.")
        while let command = readLine() {
            switch command {
            case "status": print(await host.status().rawValue)
            case "present": print(await host.present().rawValue)
            case "end":
                print(await host.end().rawValue)
                return
            default: print("Enter status, present, or end.")
            }
        }
        _ = await host.end()
    }
}
