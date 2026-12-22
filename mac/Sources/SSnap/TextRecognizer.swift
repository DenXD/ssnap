import AppKit
import Vision

/// Copies the text in a screenshot to the clipboard. Runs on this Mac; nothing is uploaded.
enum TextRecognizer {
    static func copyText(from url: URL, on area: CGRect? = nil) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            Toast.show("Couldn't read the screenshot", on: area)
            return
        }
        copyText(from: image, on: area)
    }

    static func copyText(from image: CGImage, on area: CGRect? = nil) {
        // Usually instant, but the first time after a macOS update the text model has to load.
        let slow = DispatchWorkItem { Toast.show("Reading text…", on: area) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: slow)
        Task.detached(priority: .userInitiated) {
            let result = Result { try recognize(image) }
            await MainActor.run {
                slow.cancel()
                switch result {
                case .success(let lines) where lines.isEmpty:
                    Toast.show("No text found", on: area)
                case .success(let lines):
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                    Toast.show("Copied \(lines.count) \(lines.count == 1 ? "line" : "lines") of text", on: area)
                case .failure(let error):
                    Toast.show("Couldn't read the text: \(error.localizedDescription)", on: area)
                }
            }
        }
    }

    static func recognize(_ image: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = languages(supported: (try? request.supportedRecognitionLanguages()) ?? [])
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    /// The user's languages first, by language code (ru-UA matches ru-RU), and always English.
    private static func languages(supported: [String]) -> [String] {
        let code = { (id: String) in id.split(separator: "-").first.map(String.init) ?? id }
        var result: [String] = []
        for preferred in Locale.preferredLanguages + ["en-US"] {
            let match = supported.first { $0 == preferred } ?? supported.first { code($0) == code(preferred) }
            if let match, !result.contains(match) { result.append(match) }
        }
        return result
    }
}
