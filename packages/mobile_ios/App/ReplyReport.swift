import SwiftUI

private let reportEndpoint = URL(string: "https://reports.verdeai.dev/v1/reply")!
let verdePrivacyURL = URL(string: "https://verdeai.dev/privacy")!
private let maxReplyReportLength = 1000
private let replyReportSecrets = try! NSRegularExpression(
    pattern: #"-----BEGIN [A-Z ]*PRIVATE KEY-----|\bBearer\s+[A-Za-z0-9._~-]{8,}|\b(?:sk-(?:proj-)?|gh[pousr]_|github_pat_|xai-|AIza)[A-Za-z0-9_-]{12,}|\beyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+|\bverde://pair\b|https?://[^\s<>]*(?:[?&](?:grant|token|code)=|/pair(?:[/?#]|$))"#,
    options: .caseInsensitive
)

private struct ReplyReport: Encodable {
    let excerpt: String
    let id = UUID().uuidString.lowercased()
}

private struct ReplyReportResponse: Decodable {
    let outcome: String
}

private final class ReplyReportDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private enum ReplyReportSender {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration, delegate: ReplyReportDelegate(), delegateQueue: nil)
    }()

    static func send(_ report: ReplyReport) async -> String? {
        do {
            var request = URLRequest(url: reportEndpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(report)
            let (data, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                if (try? JSONDecoder().decode(ReplyReportResponse.self, from: data).outcome) == "sent" {
                    return nil
                }
            case 429:
                return "Too many reports right now. Try again later."
            case 400:
                return "This report was rejected. Remove private details or credentials, then try again."
            default:
                break
            }
            return "Verde couldn’t confirm delivery. You can try again with the same report."
        } catch {
            return "Verde couldn’t confirm delivery. Check your connection and try again."
        }
    }
}

struct ReplyReportPage: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var text = ""
    @State private var report: ReplyReport?
    @State private var reviewing = false
    @State private var sending = false
    @State private var sent = false
    @State private var error: String?

    private var excerpt: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            if sent {
                Section {
                    Text("Report sent to the Verde team.")
                    Button("Done") { dismiss() }
                }
            } else if reviewing, let report {
                Section("Preview report") {
                    Text("Only the text below will be sent to the Verde team for review.")
                    Text(report.excerpt).textSelection(.enabled)
                }
                Section {
                    Button(sending ? "Sending…" : "Send report") { send(report) }.disabled(sending)
                    Button("Edit") {
                        reviewing = false
                        error = nil
                    }.disabled(sending)
                }
            } else {
                Section {
                    Text("Paste a short excerpt or describe the AI reply you want to report, including a spoken reply.")
                    TextEditor(text: $text)
                        .frame(minHeight: 104)
                        .focused($editing)
                        .accessibilityLabel("Reply excerpt or description")
                        .onChange(of: text) { _, _ in error = nil }
                    Text("\(excerpt.utf16.count) / \(maxReplyReportLength)").foregroundStyle(VerdeTheme.muted)
                } footer: {
                    Text("Leave out passwords, API keys, pairing links and private workspace details.")
                }
                Section {
                    Button("Preview report") { preview() }
                        .disabled(excerpt.isEmpty || excerpt.utf16.count > maxReplyReportLength)
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            if !sent {
                Section { Link("Privacy policy", destination: verdePrivacyURL).disabled(sending) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(VerdeTheme.background)
        .modifier(ReadableListWidth())
        .navigationTitle("Report a reply").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(sending)
        .interactiveDismissDisabled(sending)
    }

    private func preview() {
        let range = NSRange(excerpt.startIndex..<excerpt.endIndex, in: excerpt)
        guard replyReportSecrets.firstMatch(in: excerpt, range: range) == nil else {
            error = "Remove credentials and pairing links before sending."
            return
        }
        editing = false
        if report?.excerpt != excerpt { report = ReplyReport(excerpt: excerpt) }
        reviewing = true
    }

    private func send(_ report: ReplyReport) {
        error = nil
        sending = true
        Task {
            error = await ReplyReportSender.send(report)
            sent = error == nil
            sending = false
        }
    }
}
