import Foundation
import Testing

@testable import SealedSealStorage

@Suite(.timeLimit(.minutes(5))) struct HandoffSignalTests {
    @Test func signalArrives() async {
        let signal = HandoffSignal(name: "com.sealedseal.test.\(UUID().uuidString)")
        // Registered before this returns, so nothing sent later is missed.
        let arrivals = signal.arrivals()
        signal.send()
        for await _ in arrivals { break }
    }

    /// A build without the App Group, such as every unsigned one.
    @Test func bundleWithoutGroupHasNoContainer() {
        #expect(HandoffDescriptor.container(for: .main) == nil)
    }
}
