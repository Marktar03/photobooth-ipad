import SwiftUI

struct ContentView: View {
    @ObservedObject var model: BoothModel
    @ObservedObject var hub: CameraHub
    @ObservedObject var camera: CanonCamera
    @ObservedObject var printer: ThermalPrinter
    @ObservedObject var log: DiagnosticLog
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                profileSection
                shootingSection
                cameraSection
                printerSection
                stripSection
                logSection
            }
            .navigationTitle("Impostazioni")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Chiudi") { dismiss() }
                }
            }
        }
    }

    private var profileSection: some View {
        Section {
            Picker("In fondo alla striscia", selection: $model.profile) {
                ForEach(FooterProfile.allCases) { Text($0.name).tag($0) }
            }
            Image(uiImage: StripRenderer.footerSample(model.profile))
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 340)
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Esempio: \(model.profile.name)")
        } header: {
            Text("Profilo")
        } footer: {
            Text("Vale dalla prossima striscia. Le strisce già salvate si ristampano con il profilo che avevano.")
        }
    }

    private var shootingSection: some View {
        Section {
            Picker("Fotocamera", selection: $hub.choice) {
                Text("Automatica").tag(CameraHub.automatic)
                Text("Canon").tag(CameraHub.canonID)
                ForEach(hub.ipad.devices, id: \.uniqueID) { device in
                    Text(IPadCamera.name(of: device)).tag(device.uniqueID)
                }
                if isChoiceMissing { Text("Fotocamera non collegata").tag(hub.choice) }
            }
            LabeledContent("In uso ora", value: hub.activeName)
            Stepper(value: $hub.interval, in: 1...10) {
                LabeledContent("Intervallo tra gli scatti",
                               value: hub.interval == 1 ? "1 secondo" : "\(hub.interval) secondi")
            }
            Toggle("Diretta durante gli scatti", isOn: $hub.liveWhileShooting)
            Toggle("Flash dello schermo (fotocamera frontale)", isOn: $hub.screenFlash)
        } header: {
            Text("Scatti")
        } footer: {
            Text("Automatica usa la Canon quando è collegata e pronta, altrimenti la fotocamera frontale dell'iPad. Con la Canon e l'autofocus è meglio non scendere sotto i 3 secondi; con il flash servono circa 5 secondi, per dargli il tempo di ricaricarsi.")
        }
    }

    private var isChoiceMissing: Bool {
        hub.choice != CameraHub.automatic && hub.choice != CameraHub.canonID
            && !hub.ipad.devices.contains { $0.uniqueID == hub.choice }
    }

    private var cameraSection: some View {
        Section("Canon") {
            LabeledContent("Stato", value: camera.status)
            Button("Collega la Canon") { camera.start() }
                .disabled(camera.isConnected)
            Toggle("Autofocus", isOn: $camera.autofocus)
            Button("Scatta una foto") { Task { await camera.shoot() } }
                .disabled(!camera.canShoot)
        }
    }

    private var printerSection: some View {
        Section("Stampantina") {
            LabeledContent("Stato", value: printer.status)
            Button("Collega la stampantina") { printer.start() }
                .disabled(printer.isReady)
            VStack(alignment: .leading) {
                Text("Intensità di stampa")
                Slider(value: $printer.darkness, in: 4000...30000, step: 1000)
                    .accessibilityLabel("Intensità di stampa")
            }
            Button("Stampa la pagina di prova") {
                Task {
                    await printer.printRows(StripRenderer.rows(from: StripRenderer.testPage(), enhance: false))
                }
            }
            .disabled(!printer.isReady || printer.isPrinting)
        }
    }

    private var stripSection: some View {
        Section("Prova striscia con la Canon") {
            if camera.photos.isEmpty {
                Text("Le ultime quattro foto ricevute compaiono qui.")
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    ForEach(Array(camera.photos.enumerated()), id: \.offset) { _, photo in
                        Image(uiImage: photo)
                            .resizable()
                            .scaledToFit()
                            .frame(height: 130)
                    }
                }
                Button("Stampa la striscia") {
                    let photos = (0..<4).map { camera.photos[$0 % camera.photos.count] }
                    let strip = StripRenderer.strip(photos, style: .print)
                    Task { await printer.printRows(StripRenderer.rows(from: strip, enhance: true)) }
                }
                .disabled(!printer.isReady || printer.isPrinting)
            }
        }
    }

    private var logSection: some View {
        Section("Registro") {
            ShareLink("Condividi il registro", item: log.text)
                .disabled(log.lines.isEmpty)
            Text(log.lines.suffix(25).joined(separator: "\n"))
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
    }
}
