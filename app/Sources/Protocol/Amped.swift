struct Amped: Codable, Equatable {
    var keepAwake: Bool
    var lidClosed: Bool
}

struct AmpedChange: Codable {
    var keepAwake: Bool?
    var lidClosed: Bool?
}
