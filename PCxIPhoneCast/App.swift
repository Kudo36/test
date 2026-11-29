import SwiftUI
import ReplayKit

@main
struct PCxIPhoneCastApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    var body: some View {
        VStack(spacing: 24) {
            Text("PCxIPhoneCast")
                .font(.title.bold())
            Text("Sẵn sàng truyền phát qua USB (:23456)")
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

            Text("1. Bấm vào vòng tròn trên → chọn PCxIPhoneCast → Bắt đầu truyền phát.\n2. Trên PC bấm nút ReplayKit USB.")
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
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 88, height: 88))
        picker.preferredExtension = "com.tienminh.pcxiphonecast.broadcast"
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
