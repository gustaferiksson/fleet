import Foundation

struct Approvals: Codable, Equatable {
    struct Dialog: Codable, Hashable, Identifiable {
        let id: String
        let app: String?
        let text: [String]
        let buttons: [String]
        let needsPassword: Bool
        var isReport: Bool? = nil
    }

    let trusted: Bool
    let locked: Bool
    var dialogs: [Dialog]
    let notifyAfter: Int?

    static func refuses(_ button: String) -> Bool {
        ["Don\u{2019}t Allow", "Deny", "Cancel", "Not Now", "Later", "Ignore"].contains(button)
    }
}

struct ApprovalSettings: Codable {
    let notifyAfter: Int
}

struct ApprovalAnswer: Codable {
    let id: String
    let button: String
    let password: String?
}
