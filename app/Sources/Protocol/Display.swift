import Foundation

struct Display: Codable, Equatable {
    struct Size: Codable, Hashable {
        let width: Int
        let height: Int
        let retina: Bool
    }

    let size: Size
    let virtual: Bool
    let sizes: [Size]
}
