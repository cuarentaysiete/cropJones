import SwiftUI

@main
struct CropJonesApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("CropJones") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 860, minHeight: 560)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
