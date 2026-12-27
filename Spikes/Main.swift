import Foundation
import LimberCore

/// 第 0 阶段的四个验证。会联网的都花钱，花多少写在每一项后面。
@main
enum Main {
    static let help = """
        swift run Spikes <哪一个>
          check       看 key 能用哪些模型。不花钱
          link        整条链路：打字、图片、开口各走一遍。约 1.5 分钟，$0.1
          interrupt   做到一半改主意，比较几种处理办法，6 场同时跑。约 1 分钟，$0.1。加 --wait 是干等它转交
          stop        喊停之后，下一句还能不能转交。3 场同时跑，约 40 秒，$0.06
          video       WebRTC 送画面。约半分钟，$0.05
          collect     拍开着的窗口，攒 30 道点击题。不联网
          sheet       改过题之后重画一览图
          aim         把题交给 Luna 和 Terra 点。约 $0.4
          mosaic      拼图看不看得懂。约 $0.7
        加 --terra 就把 link、interrupt、video 的后台换成 Terra
        """

    static func main() async {
        let args = CommandLine.arguments.dropFirst()
        var p = Preferences()
        if args.contains("--terra") { p.model = .terra }
        do {
            switch args.first {
            case "check": try await CheckSpike.run()
            case "link": try await LinkSpike.run(p)
            case "interrupt": try await InterruptSpike.run(p, args.contains("--wait") ? Array(repeating: .wait, count: 5) : [.drop, .drop, .amend, .amend, .amend, .unanswered])
            case "stop": try await StopSpike.run(p)
            case "video": try await VideoSpike.run(p)
            case "collect": try await AimSpike.collect()
            case "sheet": try AimSpike.redraw()
            case "aim": try await AimSpike.run([(.luna, .low), (.luna, .none), (.terra, .low)])
            case "mosaic": try await MosaicSpike.run([.luna, .terra])
            default: say(help)
            }
        } catch {
            say("没做成：\(error)")
            exit(1)
        }
    }
}
