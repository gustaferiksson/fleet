enum DeviceModel: String, CaseIterable, Identifiable {
    case thinkCentreM720q = "thinkcentre-m720q"
    case piZero2W = "pi-zero-2-w"
    case macBookPro14 = "macbook-pro-14"
    case macMini = "mac-mini"

    var id: Self { self }

    init?(hardware: String) {
        switch hardware {
        case "Mac15,6": self = .macBookPro14
        case "Mac16,10", "Mac16,11", "Mac17,16", "Mac18,5": self = .macMini
        case let name where name.contains("M720q"): self = .thinkCentreM720q
        case let name where name.hasPrefix("Raspberry Pi Zero 2"): self = .piZero2W
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .thinkCentreM720q: "ThinkCentre M720q"
        case .piZero2W: "Raspberry Pi Zero 2 W"
        case .macBookPro14: "MacBook Pro, 14-inch, M3 Pro"
        case .macMini: "Mac mini"
        }
    }
}
