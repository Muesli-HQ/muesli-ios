import Foundation

/// Names the device Muesli runs on, so copy says "iPad" on an iPad instead of "iPhone".
///
/// Reads the hardware model rather than `UIDevice`, which is main-actor isolated, so any
/// code (status strings built off the main actor included) can use it.
enum DeviceKind {
    static let isPad: Bool = {
        let environment = ProcessInfo.processInfo.environment
        let model = environment["SIMULATOR_MODEL_IDENTIFIER"] ?? hardwareModel()
        return model.hasPrefix("iPad")
    }()

    /// "iPhone" or "iPad".
    static var name: String { isPad ? "iPad" : "iPhone" }

    /// "This iPhone" or "This iPad".
    static var thisDevice: String { "This \(name)" }

    /// SF Symbol for the device.
    static var symbol: String { isPad ? "ipad" : "iphone" }

    private static func hardwareModel() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
