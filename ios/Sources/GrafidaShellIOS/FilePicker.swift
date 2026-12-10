// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UIKit
import UniformTypeIdentifiers

/// The document picker for `POST /_native/dialog/open-file`. The picker copies what the user chooses (`asCopy: true`), so the app never holds a
/// security-scoped URL; the copies are moved into a fresh directory of the app's tmp dir, one per pick, and only their tokens reach the page.
final class FilePicker: NSObject, UIDocumentPickerDelegate {
    enum Result {
        case picked([URL])
        case cancelled
        case busy
        case failed(String)
    }

    /// `["pdf", ".png"]` as content types; anything the system does not know is dropped, and no usable type at all means any file.
    static func contentTypes(forExtensions extensions: [String]) -> [UTType] {
        let types = extensions.compactMap { raw -> UTType? in
            let trimmed = raw.hasPrefix(".") ? String(raw.dropFirst()) : raw

            return trimmed.isEmpty ? nil : UTType(filenameExtension: trimmed)
        }

        return types.isEmpty ? [.item] : types
    }

    /// Where picked copies go: `<tmp>/picked/<random>/<name>`. `name` is reduced to its last path component.
    static func destination(for source: URL, in root: URL) -> URL {
        var name = source.lastPathComponent

        if name.isEmpty || name == "." || name == ".." { name = "file" }

        return root.appendingPathComponent(ShellRandom.hex(bytes: 8), isDirectory: true).appendingPathComponent(name)
    }

    static var pickedRoot: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("picked", isDirectory: true)
    }

    private var completion: ((Result) -> Void)?
    private var selfReference: FilePicker?

    /// Main thread. One picker at a time (the caller answers `409 dialog_busy` otherwise).
    func present(types: [UTType], multiple: Bool, from presenter: UIViewController, completion: @escaping (Result) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = multiple
        picker.delegate = self

        self.completion = completion
        selfReference = self

        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        var moved: [URL] = []

        for url in urls {
            let target = Self.destination(for: url, in: Self.pickedRoot)

            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: target)
                moved.append(target)
            } catch {
                finish(.failed(error.localizedDescription))

                return
            }
        }

        finish(moved.isEmpty ? .cancelled : .picked(moved))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(.cancelled)
    }

    private func finish(_ result: Result) {
        let done = completion
        completion = nil
        selfReference = nil
        done?(result)
    }
}
