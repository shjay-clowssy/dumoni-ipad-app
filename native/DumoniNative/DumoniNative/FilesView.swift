import SwiftUI
import UniformTypeIdentifiers

// fix14: 파일 주고받기 화면 (대시보드 카드에서 시트로 열림).
// PC 웹 서버(8765)의 기존 파일 계약을 그대로 쓴다:
//   GET  /files           -> {"files":[{"name","size"}]}
//   GET  /download/<name> -> 파일 바이트
//   POST /upload          -> JSON {"name","data_base64"}
// 공유 폴더는 PC의 Dumoni.exe 옆 shared_files 폴더.
struct FilesView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("dumoni.address") private var address = ""

    @State private var files: [RemoteFile] = []
    @State private var statusText: String?
    @State private var isBusy = false
    @State private var showImporter = false
    @State private var shareURL: ShareItem?

    private struct RemoteFile: Identifiable, Decodable {
        let name: String
        let size: Int64
        var id: String { name }
    }

    private struct FilesResponse: Decodable {
        let files: [RemoteFile]
    }

    private struct ShareItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private var host: String { SessionController.normalizeHost(address) }

    private var baseURL: String { "http://\(host):8765" }

    private static var session: URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config)
    }

    var body: some View {
        ZStack {
            Color.dumoniBG.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("파일 주고받기")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                    Spacer()
                    Button("닫기") { dismiss() }
                        .font(.subheadline)
                }
                Text("PC의 shared_files 폴더에 있는 파일입니다. 파일을 누르면 받아서 저장할 수 있고, 아래 버튼으로 아이패드의 파일을 PC로 보낼 수 있습니다.")
                    .font(.footnote)
                    .foregroundColor(.dumoniGray)

                Button {
                    showImporter = true
                } label: {
                    HStack {
                        Image(systemName: "square.and.arrow.up")
                        Text("아이패드에서 파일 보내기")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || host.isEmpty)

                if let statusText {
                    Text(statusText)
                        .font(.footnote)
                        .foregroundColor(.dumoniGray)
                }
                if isBusy {
                    ProgressView()
                        .tint(.white)
                }

                List {
                    ForEach(files) { file in
                        Button {
                            Task { await download(file) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "doc")
                                    .foregroundColor(.dumoniGray)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.name)
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                    Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                        .font(.caption)
                                        .foregroundColor(.dumoniGray)
                                }
                                Spacer()
                                Image(systemName: "square.and.arrow.down")
                                    .foregroundColor(.dumoniGray)
                            }
                        }
                        .listRowBackground(Color.dumoniCard)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .padding(20)
        }
        .task {
            await reload()
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await upload(url) }
            }
        }
        .sheet(item: $shareURL) { item in
            ShareSheet(activityItems: [item.url])
        }
    }

    private func reload() async {
        guard !host.isEmpty else {
            statusText = "PC 주소가 없습니다. 먼저 연결해 주세요."
            return
        }
        guard let url = URL(string: "\(baseURL)/files") else { return }
        do {
            let (data, response) = try await Self.session.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                statusText = "목록을 가져오지 못했습니다."
                return
            }
            files = try JSONDecoder().decode(FilesResponse.self, from: data).files
            if files.isEmpty {
                statusText = "공유 폴더가 비어 있습니다."
            }
        } catch {
            statusText = "PC에 연결하지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func download(_ file: RemoteFile) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let encoded = file.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.name
        guard let url = URL(string: "\(baseURL)/download/\(encoded)") else { return }
        do {
            let (data, response) = try await Self.session.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                statusText = "받지 못했습니다: \(file.name)"
                return
            }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
            try data.write(to: dest, options: .atomic)
            statusText = "받았습니다: \(file.name)"
            shareURL = ShareItem(url: dest)
        } catch {
            statusText = "받지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func upload(_ url: URL) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let name = url.lastPathComponent
            guard let endpoint = URL(string: "\(baseURL)/upload") else { return }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "name": name,
                "data_base64": data.base64EncodedString(),
            ])
            let (_, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                statusText = "보내지 못했습니다: \(name)"
                return
            }
            statusText = "보냈습니다: \(name)"
            await reload()
        } catch {
            statusText = "보내지 못했습니다: \(error.localizedDescription)"
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
