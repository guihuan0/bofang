import CoreFoundation
import UIKit
import WebKit

/// JS <-> Swift 的桥。JS 发 {id, cmd, args}，Swift 用
/// window.__pipiResolve(id, ok, payload) 回话。
final class Bridge: NSObject, WKScriptMessageHandler {

    static let name = "pipi"
    weak var webView: WKWebView?

    private let queue = DispatchQueue(label: "pipi.bridge", qos: .userInitiated)
    private let mediaQueue = DispatchQueue(label: "pipi.media", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    var onAppearance: ((String) -> Void)?
    var onShareFiles: (([URL]) -> Void)?
    var onSharePicker: (([URL]) -> Void)?
    private lazy var player = NativePlayer { [weak self] event, payload in
        guard let self = self, let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        self.webView?.evaluateJavaScript("window.__pipiPlaybackEvent && window.__pipiPlaybackEvent('\(event)', \(json));",
                                         completionHandler: nil)
    }
    static var nowPlayingIconURL: URL? {
        Bundle.main.url(forResource: "AppIcon1024", withExtension: "png")
            ?? Bundle.main.url(forResource: "AppIcon1024", withExtension: "png", subdirectory: "Web")
            ?? Bundle.main.url(forResource: "AppIcon60x60@3x", withExtension: "png")
            ?? Bundle.main.url(forResource: "AppIcon60x60@3x", withExtension: "png", subdirectory: "Web")
    }

    // MARK: - 收消息

    func userContentController(_ controller: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let reqId = body["id"] as? Int,
              let cmd = body["cmd"] as? String else { return }

        let args = body["args"] as? [Any] ?? []
        if cmd.hasPrefix("audio") || cmd == "appearance" || cmd == "shareDownload" {
            DispatchQueue.main.async { [weak self] in self?.handlePlayer(reqId, cmd, args) }
            return
        }
        let target = ["play", "cover", "lyric", "lyricSearch", "download", "dlStatus", "playlistPage"].contains(cmd) ? mediaQueue : queue
        target.async { [weak self] in
            self?.dispatch(reqId: reqId, cmd: cmd, args: args)
        }
    }

    private func handlePlayer(_ reqId: Int, _ cmd: String, _ args: [Any]) {
        let value = args.first as? NSNumber
        switch cmd {
        case "appearance":
            let mode = args.first as? String ?? "system"
            if ["system", "light", "dark"].contains(mode) { onAppearance?(mode) }
        case "shareDownload":
            handleShare(reqId, args)
            return
        case "audioLoad":
            let item = args.first as? [String: Any] ?? [:]
            let local = item["local"] as? String ?? ""
            let url = local.isEmpty ? URL(string: item["url"] as? String ?? "") : localFileURL(name: local)
            guard let url = url, (!local.isEmpty || ["http", "https"].contains(url.scheme ?? "")),
                  let token = item["token"] as? Int else {
                reply(reqId, ok: false, "音频地址无效或文件已删除")
                return
            }
            let workers = min(16, max(1, item["workers"] as? Int ?? 3))
            player.load(url, token: token, title: item["title"] as? String ?? "",
                        artist: item["artist"] as? String ?? "", workers: workers)
        case "audioPlay": player.play()
        case "audioPrepare":
            let item = args.first as? [String: Any] ?? [:]
            if let url = URL(string: item["url"] as? String ?? ""),
               ["http", "https"].contains(url.scheme ?? "") {
                player.prepare(url, workers: min(16, max(1, item["workers"] as? Int ?? 3)))
            }
        case "audioPause": player.pause()
        case "audioStop": player.stop(token: value?.intValue ?? 0)
        case "audioSeek": player.seek(value?.doubleValue ?? 0)
        case "audioLoop": player.setLoop(value?.boolValue ?? false)
        case "audioVolume": player.setVolume(value?.floatValue ?? 1)
        default: break
        }
        reply(reqId, ok: true, ["ok": true])
    }

    private func handleShare(_ reqId: Int, _ args: [Any]) {
        let name = argStr(args, 0)
        if !name.isEmpty {
            guard let file = localFileURL(name: name) else {
                reply(reqId, ok: false, "文件不存在")
                return
            }
            onShareFiles?([file])
            reply(reqId, ok: true, ["ok": true])
            return
        }
        let dir = downloadsDir
        let audioExt: Set<String> = ["mp3", "m4a", "flac", "wav", "aac", "ogg"]
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? [])
            .filter { audioExt.contains($0.pathExtension.lowercased()) }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        guard !files.isEmpty else {
            reply(reqId, ok: false, "还没有可分享的已下载歌曲")
            return
        }
        if files.count == 1 {
            onShareFiles?([files[0]])
        } else {
            onSharePicker?(files)
        }
        reply(reqId, ok: true, ["ok": true])
    }

    private func reply(_ reqId: Int, ok: Bool, _ payload: Any) {
        var json = "null"
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed]),
           let s = String(data: data, encoding: .utf8) {
            json = s
        } else if let s = payload as? String {
            json = "\"\(s.replacingOccurrences(of: "\"", with: "\\\""))\""
        } else if let n = payload as? NSNumber {
            json = n.stringValue
        }

        let js = "window.__pipiResolve && window.__pipiResolve(\(reqId), \(ok ? "true" : "false"), \(json));"
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func argStr(_ args: [Any], _ i: Int) -> String {
        guard i < args.count else { return "" }
        if let s = args[i] as? String { return s }
        if let n = args[i] as? NSNumber { return n.stringValue }
        return ""
    }

    // MARK: - 分发

    private func dispatch(reqId: Int, cmd: String, args: [Any]) {
        do {
            switch cmd {
            case "sources":
                let ordered = SoundSource.all.filter { $0.id == "vipp3" } + SoundSource.all.filter { $0.id != "vipp3" }
                let list = ordered.map { ["id": $0.id, "label": $0.label] }
                reply(reqId, ok: true, ["items": list, "default": "vipp3"])

            case "search":
                let kw = argStr(args, 0)
                let source = argStr(args, 1)
                let limit = args.count > 2 ? (args[2] as? NSNumber)?.intValue ?? 60 : 60
                let items = try ClientPool.shared.client(source).search(kw, limit: limit)
                reply(reqId, ok: true, ["items": items.map { $0.dict }])

            case "top":
                let which = argStr(args, 0)
                let source = argStr(args, 1)
                let items = try ClientPool.shared.client(source).topList(which)
                reply(reqId, ok: true, ["items": items.map { $0.dict }])

            case "play":
                let sid = argStr(args, 0)
                let source = argStr(args, 1)
                let audio = try resolvePlayback(sid: sid, title: argStr(args, 2),
                                                artist: argStr(args, 3), source: source, workers: 3)
                var payload = audio.result.dict
                payload["source"] = audio.source
                payload["id"] = audio.id
                reply(reqId, ok: true, payload)

            case "cover":
                let result = try ClientPool.shared.client(argStr(args, 1)).playURL(id: argStr(args, 0))
                reply(reqId, ok: true, ["cover": result.cover])

            case "lyric":
                let lkid = argStr(args, 0)
                let source = argStr(args, 1)
                let inline = argStr(args, 2)
                let lines = try ClientPool.shared.client(source).lyric(lkid: lkid, inline: inline)
                reply(reqId, ok: true, ["lines": lines.map { ["t": $0.t, "text": $0.text] }])

            case "lyricSearch":
                let title = argStr(args, 0)
                let artist = argStr(args, 1)
                let source = argStr(args, 2)
                let local = argStr(args, 3)
                if let file = localFileURL(name: local), let lines = localLyrics(for: file) {
                    reply(reqId, ok: true, ["found": true, "lines": lines.map { ["t": $0.t, "text": $0.text] }])
                    return
                }
                let result = try lyricSearch(title: title, artist: artist, source: source)
                if let cover = result["cover"] as? String, let file = localFileURL(name: argStr(args, 3)) {
                    saveDownloadCover(cover, audio: file)
                }
                reply(reqId, ok: true, result)

            case "resolve":
                let title = argStr(args, 0)
                let artist = argStr(args, 1)
                let source = argStr(args, 2)
                let client = ClientPool.shared.client(source)
                var hit: SongItem?
                for kw in searchQueries(for: client.source.id, title: title, artist: artist) {
                    guard let items = try? client.search(kw, limit: 12), !items.isEmpty else { continue }
                    if let best = pickBest(items, title: title, artist: artist) {
                        hit = best
                        break
                    }
                }
                if let hit = hit {
                    reply(reqId, ok: true, ["ok": true, "song": hit.dict])
                } else {
                    reply(reqId, ok: true, ["ok": false, "error": "本站没搜到这首歌"])
                }

            case "download":
                let sid = argStr(args, 0)
                let title = argStr(args, 1)
                let artist = argStr(args, 2)
                let source = argStr(args, 3)
                let workers = workerCount(args, index: 4, fallback: 4, maximum: 16)
                let started = try prepareDownload(sid: sid, title: title,
                                                  artist: artist, source: source, workers: workers,
                                                  cover: argStr(args, 5))
                reply(reqId, ok: true, started)

            case "playlistPage":
                guard let url = URL(string: argStr(args, 0)), url.scheme == "https",
                      Self.playlistHosts.contains(url.host ?? "") else {
                    throw PipiError.message("不支持这个歌单链接")
                }
                var request = URLRequest(url: url, timeoutInterval: 12)
                request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36",
                                 forHTTPHeaderField: "User-Agent")
                URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                          let finalURL = http.url, Self.playlistHosts.contains(finalURL.host ?? ""),
                          let data = data, data.count <= 8 * 1024 * 1024,
                          let html = String(data: data, encoding: .utf8) else {
                        self?.reply(reqId, ok: false, "歌单页面打不开，请确认链接公开可访问")
                        return
                    }
                    self?.reply(reqId, ok: true, ["html": html, "url": finalURL.absoluteString])
                }.resume()

            case "downloads":
                reply(reqId, ok: true, ["items": listDownloads()])

            case "dlStatus":
                let tid = argStr(args, 0)
                reply(reqId, ok: true, ["job": dlStatus(tid)])

            case "deleteDownload":
                let name = argStr(args, 0)
                try deleteDownload(name: name)
                reply(reqId, ok: true, ["items": listDownloads()])

            default:
                reply(reqId, ok: false, "未知命令: \(cmd)")
            }
        } catch {
            reply(reqId, ok: false, error.localizedDescription)
        }
    }

    // MARK: - 歌词借用

    private func localLyrics(for audio: URL) -> [LyricLine]? {
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        for base in [audio, audio.deletingPathExtension()] {
            for ext in ["lrc", "LRC"] {
                let url = base.appendingPathExtension(ext)
                guard let file = try? FileHandle(forReadingFrom: url) else { continue }
                defer { try? file.close() }
                guard let data = try? file.read(upToCount: 1024 * 1024 + 1),
                      data.count <= 1024 * 1024 else { continue }
                let encodings: [String.Encoding] = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
                    ? [.utf16] : [.utf8, gb18030]
                for encoding in encodings {
                    guard let raw = String(data: data, encoding: encoding) else { continue }
                    let text = raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
                    let lines = LRCParser.parse(text)
                    if !lines.isEmpty { return lines }
                }
            }
        }
        return nil
    }

    private static let genericArtists: Set<String> = [
        "dj", "未知", "群星", "佚名", "网络歌手", "unknown", "various artists", "本地文件", ""
    ]

    private func searchQueries(for candidate: String, title: String, artist: String) -> [String] {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return [] }
        if candidate == "vipp3" || candidate == "aac" {
            return [t]
        }
        if !Self.genericArtists.contains(a.lowercased()) && a.count > 1 {
            return ["\(t) \(a)", t]
        }
        return [t]
    }

    private func lyricSearch(title: String, artist: String, source: String) throws -> [String: Any] {
        let client = ClientPool.shared.client(source)
        var best: SongItem?
        for kw in searchQueries(for: client.source.id, title: title, artist: artist) {
            guard let items = try? client.search(kw, limit: 12), !items.isEmpty else { continue }
            if let hit = pickBest(items, title: title, artist: artist) {
                best = hit
                break
            }
        }
        guard let best = best else {
            return ["found": false, "lines": [] as [[String: Any]]]
        }
        let r = try client.playURL(id: best.id)
        guard r.ok else { return ["found": false, "lines": [] as [[String: Any]]] }
        let lines = try client.lyric(lkid: r.lkid, inline: r.lrc)
        return [
            "found": !lines.isEmpty,
            "lines": lines.map { ["t": $0.t, "text": $0.text] },
            "title": best.title,
            "artist": best.artist,
            "cover": r.cover,
        ]
    }

    private func norm(_ s: String) -> String {
        var t = s.lowercased()
        t = t.replacingOccurrences(of: "[\\(（\\[【].*?[\\)）\\]】]", with: "",
                                   options: .regularExpression)
        t = t.replacingOccurrences(of: "[\\s\\-_·、,，.。'\"!！?？&+/]+", with: "",
                                   options: .regularExpression)
        return t
    }

    private func pickBest(_ items: [SongItem], title: String, artist: String) -> SongItem? {
        let nt = norm(title)
        let na = norm(artist)
        if nt.isEmpty { return nil }

        var best: SongItem?
        var bestScore = 0

        for it in items {
            let itTitle = norm(it.title)
            let itArtist = norm(it.artist)
            if itTitle.isEmpty { continue }

            var score = 0
            if itTitle == nt {
                score = 100
            } else {
                let short = itTitle.count <= nt.count ? itTitle : nt
                let long = itTitle.count <= nt.count ? nt : itTitle
                if !short.isEmpty && long.contains(short) {
                    let ratio = Double(short.count) / Double(max(long.count, 1))
                    score = ratio >= 0.5 ? 60 + Int(30 * ratio) : 10
                } else {
                    let sa = Set(nt), sb = Set(itTitle)
                    let common = Double(sa.intersection(sb).count)
                    let ratio = common / Double(max(sa.count, sb.count))
                    score = ratio >= 0.6 ? Int(40 * ratio) : 0
                }
            }
            if score <= 0 { continue }
            if !na.isEmpty && !itArtist.isEmpty {
                if itArtist == na { score += 40 }
                else if itArtist.contains(na) || na.contains(itArtist) { score += 25 }
            }
            if score > bestScore {
                bestScore = score
                best = it
            }
        }
        return bestScore >= 55 ? best : nil
    }

    // MARK: - 下载

    private var downloadsDir: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Downloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func safeName(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "[\\\\/:*?\"<>|\\r\\n\\t]+", with: "_",
                                         options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if s.count > 120 { s = String(s.prefix(120)) }
        return s.isEmpty ? "未命名" : s
    }

    private func workerCount(_ args: [Any], index: Int, fallback: Int, maximum: Int) -> Int {
        guard args.indices.contains(index), let n = args[index] as? NSNumber else { return fallback }
        return min(maximum, max(1, n.intValue))
    }

    private func resolveAudio(sid: String, title: String, artist: String,
                              source: String, candidate: String) throws -> (result: PlayResult, id: String) {
        let id = try matchingSongID(sid: sid, title: title, artist: artist, source: source, candidate: candidate)
        return (try ClientPool.shared.client(candidate).playURL(id: id), id)
    }

    private func matchingSongID(sid: String, title: String, artist: String,
                                source: String, candidate: String) throws -> String {
        if candidate == source, !sid.isEmpty { return sid }
        let nt = norm(title)
        let na = norm(artist)
        guard !nt.isEmpty else {
            throw PipiError.message("缺少歌名，无法匹配音源")
        }
        let client = ClientPool.shared.client(candidate)
        for kw in searchQueries(for: candidate, title: title, artist: artist) {
            guard let songs = try? client.search(kw, limit: 12), !songs.isEmpty else { continue }
            if let exact = songs.first(where: {
                norm($0.title) == nt && (na.isEmpty || norm($0.artist) == na)
            }) {
                return exact.id
            }
            if let best = pickBest(songs, title: title, artist: artist) {
                return best.id
            }
        }
        throw PipiError.message("该音源没有找到同一首歌")
    }

    private func resolvePlayback(sid: String, title: String, artist: String, source: String,
                                 workers: Int) throws -> (result: PlayResult, source: String, id: String) {
        let preferredSource = SoundSource.find(source)?.id ?? "vipp3"
        // 先直连主源，避免成功时仍在后台白跑其它音源搜索
        if let first = try? resolveAudio(sid: sid, title: title, artist: artist,
                                         source: preferredSource, candidate: preferredSource),
           first.result.ok {
            return (first.result, preferredSource, first.id)
        }
        let fallbackCandidates = ["vipp3", "aac", "33ve"].filter { $0 != preferredSource }
        for candidate in fallbackCandidates {
            if let result = try? resolveAudio(sid: sid, title: title, artist: artist,
                                              source: preferredSource, candidate: candidate),
               result.result.ok {
                return (result.result, candidate, result.id)
            }
        }
        throw PipiError.message("没有找到可播放的音源")
    }

    private var dlJobs: [String: [String: Any]] = [:]
    private static let playlistHosts: Set<String> = ["y.qq.com", "c.y.qq.com", "www.kugou.com",
                                                     "music.douyin.com", "qishui.douyin.com",
                                                     "nplserver.kuwo.cn"]

    private func prepareDownload(sid: String, title: String, artist: String,
                                 source: String, workers: Int, cover: String) throws -> [String: Any] {
        let stem = artist.isEmpty ? title : "\(artist) - \(title)"
        let taskId = UUID().uuidString
        let losslessSource = source == "aac" ? "aac" : "vipp3"
        if let candidate = SoundSource.find(losslessSource),
           let id = try? matchingSongID(sid: sid, title: title, artist: artist,
                                        source: source, candidate: losslessSource) {
            if let url = LosslessDownload.resolve(source: candidate, id: id, quality: "flac") {
                let saved = try beginDownload(taskId: taskId, url: url.absoluteString,
                                              name: safeName(stem) + ".flac", workers: workers, cover: cover,
                                              coverTrack: (id, losslessSource),
                                              lyricTrack: (losslessSource, "", ""))
                return ["ok": true, "task": taskId, "source": losslessSource, "name": saved, "lossless": true]
            }
            if let url = LosslessDownload.resolve(source: candidate, id: id, quality: "320") {
                let pathExt = url.pathExtension.lowercased()
                let ext = ["mp3", "m4a", "flac", "wav", "aac", "ogg"].contains(pathExt) ? pathExt : "mp3"
                let saved = try beginDownload(taskId: taskId, url: url.absoluteString,
                                              name: safeName(stem) + "." + ext, workers: workers, cover: cover,
                                              coverTrack: (id, losslessSource),
                                              lyricTrack: (losslessSource, "", ""))
                return ["ok": true, "task": taskId, "source": losslessSource, "name": saved, "lossless": false]
            }
        }

        var fallbacks = [source]
        for s in ["vipp3", "aac", "33ve"] where !fallbacks.contains(s) {
            fallbacks.append(s)
        }
        for fbSource in fallbacks {
            guard SoundSource.find(fbSource) != nil,
                  let resolved = try? resolveAudio(sid: sid, title: title, artist: artist,
                                                   source: source, candidate: fbSource),
                  resolved.result.ok, !resolved.result.url.isEmpty else { continue }
            let audio = resolved.result
            let pathExt = URL(string: audio.url)?.pathExtension.lowercased() ?? ""
            let ext = ["mp3", "m4a", "flac", "wav", "aac", "ogg"].contains(pathExt) ? pathExt : "mp3"
            let saved = try beginDownload(taskId: taskId, url: audio.url,
                                          name: safeName(stem) + "." + ext, workers: workers,
                                          cover: cover.isEmpty ? audio.cover : cover,
                                          coverTrack: (resolved.id, fbSource),
                                          lyricTrack: (fbSource, audio.lkid, audio.lrc))
            return ["ok": true, "task": taskId, "source": fbSource, "name": saved, "lossless": false]
        }

        return ["ok": false, "error": "找不到这首歌的下载地址"]
    }

    private func beginDownload(taskId: String, url: String, name: String, workers: Int,
                               cover: String, coverTrack: (id: String, source: String)?,
                               lyricTrack: (source: String, lkid: String, lrc: String)? = nil) throws -> String {
        guard let url = URL(string: url), ["http", "https"].contains(url.scheme ?? "") else {
            throw PipiError.message("下载地址非法")
        }

        let dir = downloadsDir
        lock.lock()
        let reserved = Set(dlJobs.values.compactMap { job -> String? in
            guard job["status"] as? String == "running" else { return nil }
            return job["name"] as? String
        })
        var file = dir.appendingPathComponent(name)
        var i = 1
        while reserved.contains(file.lastPathComponent) || FileManager.default.fileExists(atPath: file.path) {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            file = dir.appendingPathComponent("\(base) (\(i)).\(ext)")
            i += 1
        }
        let dest = file
        dlJobs[taskId] = ["status": "running", "done": 0, "total": 0, "percent": 0.0,
                          "name": dest.lastPathComponent, "error": ""]
        lock.unlock()

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(PipiClient.USER_AGENT, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        ParallelDownload.start(request, workers: workers, progress: { [weak self] done, total in
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.dlJobs[taskId]?["done"] = done
            self.dlJobs[taskId]?["total"] = total
            self.dlJobs[taskId]?["percent"] = total > 0 ? Double(done) / Double(total) * 100 : 0
        }, completion: { [weak self] result in
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            do {
                let tmp = try result.get()
                let size = try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0 else { throw PipiError.message("下载文件为空") }
                if dest.pathExtension.lowercased() == "flac" {
                    let handle = try FileHandle(forReadingFrom: tmp)
                    defer { try? handle.close() }
                    guard try handle.read(upToCount: 4) == Data([0x66, 0x4c, 0x61, 0x43]) else {
                        throw PipiError.message("下载内容不是 FLAC")
                    }
                }
                try FileManager.default.moveItem(at: tmp, to: dest)
                self.mediaQueue.async { [weak self] in
                    let fetched = (cover.isEmpty || (lyricTrack?.lkid.isEmpty == true && lyricTrack?.lrc.isEmpty == true))
                        ? coverTrack.flatMap { try? ClientPool.shared.client($0.source).playURL(id: $0.id) }
                        : nil
                    let remote = cover.isEmpty ? (fetched?.cover ?? "") : cover
                    self?.saveDownloadCover(remote, audio: dest)
                    if let lt = lyricTrack {
                        let lkid = lt.lkid.isEmpty ? (fetched?.lkid ?? "") : lt.lkid
                        let inline = lt.lrc.isEmpty ? (fetched?.lrc ?? "") : lt.lrc
                        let text = ClientPool.shared.client(lt.source).lyricText(lkid: lkid, inline: inline)
                        if !text.isEmpty {
                            let lrcURL = dest.deletingPathExtension().appendingPathExtension("lrc")
                            if !FileManager.default.fileExists(atPath: lrcURL.path) {
                                try? text.write(to: lrcURL, atomically: true, encoding: .utf8)
                            }
                        }
                    }
                }
                self.dlJobs[taskId] = ["status": "done", "done": size, "total": size,
                                       "percent": 100.0, "name": dest.lastPathComponent, "error": ""]
            } catch {
                self.dlJobs[taskId] = ["status": "error", "error": error.localizedDescription,
                                       "name": dest.lastPathComponent, "done": 0, "total": 0, "percent": 0.0]
            }
        })
        return dest.lastPathComponent
    }

    private func dlStatus(_ taskId: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return dlJobs[taskId] ?? ["status": "error", "error": "任务不存在"]
    }

    private func listDownloads() -> [[String: Any]] {
        let dir = downloadsDir
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return [] }

        var out: [[String: Any]] = []
        let audioExt: Set<String> = ["mp3", "m4a", "flac", "wav", "aac", "ogg"]

        for f in files {
            let ext = f.pathExtension.lowercased()
            if !audioExt.contains(ext) { continue }
            let values = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0

            let stem = (f.lastPathComponent as NSString).deletingPathExtension
            var title = stem
            var artist = ""
            if let r = stem.range(of: " - ") {
                artist = String(stem[stem.startIndex..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                title = String(stem[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            }

            let cover = f.appendingPathExtension("cover.jpg")
            var item: [String: Any] = [
                "name": f.lastPathComponent,
                "title": title,
                "artist": artist,
                "size": size,
                "mtime": mtime,
                "ext": ext,
            ]
            if FileManager.default.fileExists(atPath: cover.path),
               let encoded = f.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                item["cover"] = "pipilocal://cover/\(encoded)"
            }
            out.append(item)
        }
        out.sort { ($0["mtime"] as? Double ?? 0) > ($1["mtime"] as? Double ?? 0) }
        return out
    }

    private func deleteDownload(name: String) throws {
        let base = (name as NSString).lastPathComponent
        guard base == name, !base.isEmpty, base != ".", base != ".." else {
            throw PipiError.message("无效的下载文件名")
        }
        let path = downloadsDir.appendingPathComponent(base)
        lock.lock()
        defer { lock.unlock() }
        let stem = path.deletingPathExtension()
        let extras = [
            path.appendingPathExtension("cover.jpg"),
            stem.appendingPathExtension("lrc"),
            stem.appendingPathExtension("LRC"),
            path.appendingPathExtension("lrc"),
        ]
        for extra in extras {
            if FileManager.default.fileExists(atPath: extra.path) {
                try? FileManager.default.removeItem(at: extra)
            }
        }
        if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
    }

    private func saveDownloadCover(_ cover: String, audio: URL) {
        guard let url = URL(string: cover), ["http", "https"].contains(url.scheme ?? "") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let data = data, let image = UIImage(data: data),
                  let jpeg = image.jpegData(compressionQuality: 0.85) else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard FileManager.default.fileExists(atPath: audio.path) else { return }
            try? jpeg.write(to: audio.appendingPathExtension("cover.jpg"), options: .atomic)
        }.resume()
    }

    /// 给本地播放用的 file:// 地址
    func localFileURL(name: String) -> URL? {
        let base = (name as NSString).lastPathComponent
        guard !base.isEmpty else { return nil }
        let p = downloadsDir.appendingPathComponent(base)
        guard FileManager.default.fileExists(atPath: p.path) else { return nil }
        return p
    }
}
