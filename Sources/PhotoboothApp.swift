import SwiftUI
import UIKit

@main
struct PhotoboothApp: App {
    @StateObject private var camera: CanonCamera
    @StateObject private var printer: ThermalPrinter
    @StateObject private var booth: BoothModel

    init() {
        let camera = CanonCamera()
        let printer = ThermalPrinter()
        _camera = StateObject(wrappedValue: camera)
        _printer = StateObject(wrappedValue: printer)
        _booth = StateObject(wrappedValue: BoothModel(camera: camera, printer: printer))
    }

    var body: some Scene {
        WindowGroup {
            BoothView(model: booth, camera: camera, printer: printer)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
    }
}
