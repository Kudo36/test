import SwiftUI
import ReplayKit
import Network

@main
struct PCxIPhoneCastApp: App {
    @StateObject private var relay = UsbRelayServer()

    var body: some Scene {
        WindowGroup {
            ContentView(relay: relay)
                .onAppear { relay.start() }
        }
    }
}

struct ContentView: View {
    @ObservedObject var relay: UsbRelayServer

    var body: some View {
        VStack(spacing: 24) {
            Text("PCxIPhoneCast")
                .font(.title.bold())
            Text(relay.status)
                .font(.subheadline)
                .foregroundColor(.secondary)

            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 96, height: 96)
                Circle()
                    .stroke(Color.accentColor, lineWidth: 2)
                    .frame(width: 96, height: 96)
                BroadcastPickerView()
                    .frame(width: 88, height: 88)
            }

            Text("Bấm vào vòng tròn ở trên để Bắt đầu / Dừng truyền màn hình qua USB (port 23456).\nĐiều khiển cảm ứng vẫn đi qua PC HID.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal)
        }
        .padding()
    }
}

struct BroadcastPickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.preferredExtension = "com.tienminh.pcxiphonecast.broadcast"
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

final class UsbRelayServer: ObservableObject {
    @Published var status = "Starting..."
    private var usbListener: NWListener?
    private var extListener: NWListener?
    private var usbClients: [NWConnection] = []
    private let queue = DispatchQueue(label: "pcxiphone.relay")

    func start() {
        guard usbListener == nil else { return }
        do {
            let usb = try NWListener(using: .tcp, on: 23456)
            usb.newConnectionHandler = { [weak self] conn in
                self?.acceptUsbClient(conn)
            }
            usb.start(queue: queue)
            usbListener = usb

            let ext = try NWListener(using: .tcp, on: 23457)
            ext.newConnectionHandler = { [weak self] conn in
                self?.acceptExtension(conn)
            }
            ext.start(queue: queue)
            extListener = ext

            DispatchQueue.main.async {
                self.status = "Listening on USB :23456"
            }
        } catch {
            DispatchQueue.main.async {
                self.status = "Listen error: \(error.localizedDescription)"
            }
        }
    }

    private func acceptUsbClient(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.queue.async { self?.usbClients.removeAll { $0 === conn } }
            } else if case .failed = state {
                self?.queue.async { self?.usbClients.removeAll { $0 === conn } }
            }
        }
        conn.start(queue: queue)
        usbClients.append(conn)
    }

    private func acceptExtension(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveLoop(conn)
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                for client in self.usbClients {
                    client.send(content: data, completion: .contentProcessed { _ in })
                }
            }
            if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receiveLoop(conn)
            }
        }
    }
}
