import Foundation

struct InboundSessionRow: Identifiable {
    let id: UUID
    let name: String
    let selected: Bool
    let controlling: Bool
    let canSelect: Bool
    let controlRequested: Bool
    let screenWall: Bool
    let presenting: Bool
    let handRaised: Bool

    func status(english: Bool) -> String {
        if english {
            if presenting { return handRaised ? "Hand raised · View only" : "Presentation · View only" }
            if screenWall { return "Screen wall · View only" }
            if controlling { return "Controlling" }
            if controlRequested { return "Requesting control · View only" }
            return selected ? "Assigned · Input not active" : "View only"
        }
        if presenting { return handRaised ? "已举手 · 仅观看" : "演示 · 仅观看" }
        if screenWall { return "屏幕墙共享 · 仅观看" }
        if controlling { return "持有控制权" }
        if controlRequested { return "已申请键鼠控制 · 仅观看" }
        return selected ? "已指定 · 输入权限未生效" : "仅观看"
    }
}
