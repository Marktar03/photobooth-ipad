import SwiftUI
import UIKit

@main
struct PhotoboothApp: App {
    @StateObject private var camera = CanonCamera()
    @StateObject private var printer = ThermalPrinter()

    var body: some Scene {
        WindowGroup {
            ContentView(camera: camera, printer: printer, log: DiagnosticLog.shared)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
    }
}
