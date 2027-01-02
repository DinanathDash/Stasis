import Foundation

@objc protocol HelperProtocol {
    func readBatteryMetrics(
        includeProcessorPower: Bool,
        reply: @escaping @Sendable (Double, Double, Double, NSNumber?, String?) -> Void
    )
    func readAdapterMetrics(
        reply: @escaping @Sendable (Double, Double, Double, String?) -> Void
    )
    func getCapabilities(
        reply: @escaping @Sendable (Bool, Bool, Bool, Bool, Bool, Bool) -> Void
    )
}
