import UIKit
import UniformTypeIdentifiers

/// Lightweight iOS Share Extension that stages shared images and PDFs into the App Group container
/// and hands off immediately to the main Verde app (`verde://share?id=<batchID>`) so the user picks
/// a companion or recent chat and adds a message in the full app.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let doneButton = UIButton(type: .system)
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.text = "Opening verde…"
        statusLabel.font = UIFont.preferredFont(forTextStyle: .body)
        statusLabel.textColor = UIColor.label
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        doneButton.translatesAutoresizingMaskIntoConstraints = false
        doneButton.setTitle("Done", for: .normal)
        doneButton.isHidden = true
        doneButton.addTarget(self, action: #selector(dismissExtension), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [spinner, statusLabel, doneButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { await processAndHandoff() }
    }

    @objc private func dismissExtension() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    @MainActor
    private func showError(_ message: String) {
        spinner.stopAnimating()
        spinner.isHidden = true
        statusLabel.text = message
        doneButton.isHidden = false
    }

    private func processAndHandoff() async {
        let inputItems = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("verde-share-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var files: [IncomingShareFile] = []
        var textParts: [String] = []

        for item in inputItems {
            if let text = item.attributedContentText?.string.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                textParts.append(text)
            }
            for provider in item.attachments ?? [] {
                if let file = await loadAttachmentFile(from: provider, into: tempDir, index: files.count) {
                    files.append(file)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let text = await loadPlainText(from: provider), !text.isEmpty {
                    textParts.append(text)
                }
            }
        }

        guard !files.isEmpty else {
            await MainActor.run {
                showError("Only images and PDFs can be shared to verde.")
            }
            return
        }

        let initialText = textParts.joined(separator: "\n")
        guard let batch = SharedShareQueue.stageFiles(files, initialText: initialText),
              let url = SharedShareQueue.shareURL(batchID: batch.id) else {
            await MainActor.run {
                showError("Couldn't prepare shared files for verde.")
            }
            return
        }

        let opened = await openContainingApp(url: url)
        if opened {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            await MainActor.run {
                showError("Open verde to finish sharing these files.")
            }
        }
    }

    private func loadAttachmentFile(from provider: NSItemProvider, into tempDir: URL, index: Int) async -> IncomingShareFile? {
        // Order: PDF first, then image, then generic file URL so we preserve PDF/image types accurately.
        let candidates: [(UTType, String?)] = [
            (.pdf, "application/pdf"),
            (.image, nil),
            (.fileURL, nil),
        ]
        for (utType, forcedMIME) in candidates where provider.hasItemConformingToTypeIdentifier(utType.identifier) {
            if let loaded = await loadFileRepresentation(provider: provider, typeIdentifier: utType.identifier, tempDir: tempDir, index: index, forcedMIME: forcedMIME) {
                return loaded
            }
        }
        return nil
    }

    private func loadFileRepresentation(
        provider: NSItemProvider,
        typeIdentifier: String,
        tempDir: URL,
        index: Int,
        forcedMIME: String?
    ) async -> IncomingShareFile? {
        await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let suggested = provider.suggestedName
                let urlName = url.lastPathComponent
                let name: String
                if !urlName.isEmpty && urlName != "/" {
                    name = urlName
                } else if let suggested, !suggested.isEmpty {
                    let ext = UTType(typeIdentifier)?.preferredFilenameExtension
                    name = ext.map { suggested.lowercased().hasSuffix(".\($0)") ? suggested : "\(suggested).\($0)" } ?? suggested
                } else {
                    let ext = UTType(typeIdentifier)?.preferredFilenameExtension ?? "bin"
                    name = "shared-\(index + 1).\(ext)"
                }
                let ext = (name as NSString).pathExtension
                let dest = tempDir.appendingPathComponent("src-\(index).\(ext.isEmpty ? "bin" : ext)")
                do {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: url, to: dest)
                    let resolvedUT = UTType(filenameExtension: ext) ?? UTType(typeIdentifier)
                    let mime = forcedMIME ?? resolvedUT?.preferredMIMEType
                    continuation.resume(returning: IncomingShareFile(
                        name: name,
                        mime: mime,
                        utTypeIdentifier: resolvedUT?.identifier ?? typeIdentifier,
                        sourceURL: dest
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadPlainText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                if let str = item as? String {
                    continuation.resume(returning: str.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: str.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    @MainActor
    private func openContainingApp(url: URL) async -> Bool {
        // Extension-safe responder walk (no direct UIApplication reference under APPLICATION_EXTENSION_API_ONLY=YES).
        // Try 3-arg open(_:options:completionHandler:) first (required on iOS 18+), falling back to openURL:.
        let openSelector = NSSelectorFromString("openURL:options:completionHandler:")
        let legacySelector = NSSelectorFromString("openURL:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: openSelector), let method = current.method(for: openSelector) {
                typealias OpenFunc = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, @escaping (Bool) -> Void) -> Void
                let fn = unsafeBitCast(method, to: OpenFunc.self)
                return await withCheckedContinuation { continuation in
                    fn(current, openSelector, url as NSURL, NSDictionary()) { ok in
                        continuation.resume(returning: ok)
                    }
                }
            }
            if current.responds(to: legacySelector) {
                _ = current.perform(legacySelector, with: url)
                return true
            }
            responder = current.next
        }
        return false
    }
}
