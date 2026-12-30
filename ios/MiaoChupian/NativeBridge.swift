import Foundation
import WebKit
import Photos
import UIKit

/// WKWebView 原生桥：分块接收文件、保存到相册/文件、调起系统分享。
/// JS 侧见项目根目录 native.js（window.webkit.messageHandlers.miaoNative）。
final class NativeBridge: NSObject, WKScriptMessageHandlerWithReply {
    private weak var host: UIViewController?
    private let workQueue = DispatchQueue(label: "com.miaochupian.nativebridge")
    private var uploads: [String: UploadTask] = [:]

    private final class UploadTask {
        let token: String
        let name: String
        let mime: String
        let purpose: String
        let dir: URL
        let fileURL: URL
        let handle: FileHandle

        init(token: String, name: String, mime: String, purpose: String, dir: URL, fileURL: URL, handle: FileHandle) {
            self.token = token
            self.name = name
            self.mime = mime
            self.purpose = purpose
            self.dir = dir
            self.fileURL = fileURL
            self.handle = handle
        }
    }

    init(host: UIViewController) {
        self.host = host
        super.init()
    }

    // MARK: - WKScriptMessageHandlerWithReply

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else {
            reply(replyHandler, ["ok": false, "error": "参数错误"])
            return
        }
        let payload = body["payload"] as? [String: Any] ?? [:]
        workQueue.async { [weak self] in
            guard let self = self else { return }
            switch action {
            case "beginFile":
                self.reply(replyHandler, self.beginFile(payload))
            case "appendChunk":
                self.reply(replyHandler, self.appendChunk(payload))
            case "finishFile":
                self.finishFile(payload, replyHandler: replyHandler)
            case "cancelFile":
                self.reply(replyHandler, self.cancelFile(payload))
            default:
                self.reply(replyHandler, ["ok": false, "error": "未知操作：\(action)"])
            }
        }
    }

    private func reply(_ handler: @escaping (Any?, String?) -> Void, _ obj: [String: Any]) {
        DispatchQueue.main.async { handler(obj, nil) }
    }

    // MARK: - Actions

    private func beginFile(_ payload: [String: Any]) -> [String: Any] {
        let rawName = payload["name"] as? String ?? "秒出片文件"
        let name = sanitizeName(rawName)
        let purpose = (payload["purpose"] as? String) == "share" ? "share" : "save"
        var mime = (payload["mime"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if mime.isEmpty { mime = mimeFromName(name) }
        let token = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("miao-\(token)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent(name)
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                return ["ok": false, "error": "无法创建临时文件"]
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            let task = UploadTask(token: token, name: name, mime: mime, purpose: purpose, dir: dir, fileURL: fileURL, handle: handle)
            uploads[token] = task
            return ["ok": true, "token": token]
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return ["ok": false, "error": "创建临时文件失败：\(error.localizedDescription)"]
        }
    }

    private func appendChunk(_ payload: [String: Any]) -> [String: Any] {
        guard let token = payload["token"] as? String, let task = uploads[token] else {
            return ["ok": false, "error": "保存任务不存在或已结束"]
        }
        guard let b64 = payload["base64"] as? String, let data = Data(base64Encoded: b64) else {
            return ["ok": false, "error": "文件分块解码失败"]
        }
        do {
            try task.handle.write(contentsOf: data)
            return ["ok": true]
        } catch {
            return ["ok": false, "error": "写入文件失败：\(error.localizedDescription)"]
        }
    }

    private func finishFile(_ payload: [String: Any], replyHandler: @escaping (Any?, String?) -> Void) {
        guard let token = payload["token"] as? String, let task = uploads.removeValue(forKey: token) else {
            self.reply(replyHandler, ["ok": false, "error": "保存任务不存在或已结束"])
            return
        }
        do {
            try task.handle.close()
        } catch {
            self.cleanup(task)
            self.reply(replyHandler, ["ok": false, "error": "写入文件失败：\(error.localizedDescription)"])
            return
        }

        let text = (payload["text"] as? String) ?? ""
        if task.purpose == "share" {
            presentShare(task: task, text: text, replyHandler: replyHandler)
            return
        }

        let isVideo = task.mime.hasPrefix("video/")
        let isImage = task.mime.hasPrefix("image/")
        if isVideo || isImage {
            saveToPhotos(task: task, isVideo: isVideo, replyHandler: replyHandler)
            return
        }
        saveDocument(task: task, replyHandler: replyHandler)
    }

    private func cancelFile(_ payload: [String: Any]) -> [String: Any] {
        guard let token = payload["token"] as? String else { return ["ok": false, "error": "缺少 token"] }
        if let task = uploads.removeValue(forKey: token) {
            try? task.handle.close()
            cleanup(task)
        }
        return ["ok": true]
    }

    // MARK: - Save to Photos / Files

    private func saveToPhotos(task: UploadTask, isVideo: Bool, replyHandler: @escaping (Any?, String?) -> Void) {
        let proceed: () -> Void = { [weak self] in
            PHPhotoLibrary.shared().performChanges({
                if isVideo {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: task.fileURL)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: task.fileURL)
                }
            }, completionHandler: { success, error in
                guard let self = self else { return }
                if success {
                    self.reply(replyHandler, ["ok": true, "message": "已保存到相册「秒出片」"])
                } else {
                    self.reply(replyHandler, ["ok": false, "error": "保存相册失败：\(error?.localizedDescription ?? "未知错误")"])
                }
                self.cleanup(task)
            })
        }

        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .authorized || status == .limited {
            proceed()
            return
        }
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] newStatus in
                if newStatus == .authorized || newStatus == .limited {
                    proceed()
                } else {
                    self?.reply(replyHandler, ["ok": false, "error": "没有相册权限：请到 设置 → 秒出片 → 照片 允许「添加照片」"])
                    self?.cleanup(task)
                }
            }
            return
        }
        self.reply(replyHandler, ["ok": false, "error": "没有相册权限：请到 设置 → 秒出片 → 照片 允许「添加照片」"])
        self.cleanup(task)
    }

    private func saveDocument(task: UploadTask, replyHandler: @escaping (Any?, String?) -> Void) {
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let folder = docs.appendingPathComponent("秒出片", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = uniqueDestination(in: folder, name: task.name)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: task.fileURL, to: dest)
            try? FileManager.default.removeItem(at: task.dir)
            self.reply(replyHandler, ["ok": true, "message": "已保存到「文件」App → 秒出片", "path": dest.path])
        } catch {
            self.cleanup(task)
            self.reply(replyHandler, ["ok": false, "error": "保存文件失败：\(error.localizedDescription)"])
        }
    }

    private func presentShare(task: UploadTask, text: String, replyHandler: @escaping (Any?, String?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let host = self.host else {
                self?.reply(replyHandler, ["ok": false, "error": "界面已关闭"])
                return
            }
            var top = host
            while let presented = top.presentedViewController {
                top = presented
            }
            var items: [Any] = [task.fileURL]
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(TextShareItem(text))
            }
            let av = UIActivityViewController(activityItems: items, applicationActivities: nil)
            if let pop = av.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            top.present(av, animated: true) {
                self.reply(replyHandler, ["ok": true, "message": "已打开系统分享，可发给好友或存到相册"])
            }
        }
    }

    // MARK: - Helpers

    private func cleanup(_ task: UploadTask) {
        try? FileManager.default.removeItem(at: task.dir)
    }

    private func sanitizeName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "\\/:*?\"<>|").union(.controlCharacters)
        var s = raw.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s == "." || s == ".." { s = "秒出片文件" }
        if s.count > 80 {
            let ext = (s as NSString).pathExtension
            if !ext.isEmpty && ext.count <= 9 {
                let stem = (s as NSString).deletingPathExtension
                s = String(stem.prefix(70)) + "." + ext
            } else {
                s = String(s.prefix(80))
            }
        }
        return s
    }

    private func mimeFromName(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") { return "video/mp4" }
        if lower.hasSuffix(".mov") { return "video/quicktime" }
        if lower.hasSuffix(".webm") { return "video/webm" }
        if lower.hasSuffix(".png") { return "image/png" }
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { return "image/jpeg" }
        if lower.hasSuffix(".webp") { return "image/webp" }
        if lower.hasSuffix(".srt") { return "application/x-subrip" }
        if lower.hasSuffix(".csv") { return "text/csv" }
        if lower.hasSuffix(".json") { return "application/json" }
        if lower.hasSuffix(".txt") { return "text/plain" }
        return "application/octet-stream"
    }

    private func uniqueDestination(in folder: URL, name: String) -> URL {
        var dest = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) { return dest }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for i in 1..<1000 {
            let candidate = ext.isEmpty ? "\(stem)(\(i))" : "\(stem)(\(i)).\(ext)"
            dest = folder.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: dest.path) { return dest }
        }
        return folder.appendingPathComponent("\(Int(Date().timeIntervalSince1970))_\(name)")
    }
}

private final class TextShareItem: NSObject, UIActivityItemSource {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        return text
    }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        return text
    }

    func activityViewController(_ activityViewController: UIActivityViewController, subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        return text
    }
}
