//
//  YandexMusicClient.swift
//  Yapleer
//
//  Created by SITIS on 6/25/26.
//

import Foundation
import CryptoKit

struct YandexAccountStatus {
    let id: String?
    let login: String?
    let displayName: String?
}

struct TrackCandidate: Sendable {
    let id: String
    let title: String?
    let artist: String?
}

struct TrackCandidateBatch: Sendable {
    let tracks: [TrackCandidate]
    let startsNewCycle: Bool
}

enum PlaybackSourceError: Error {
    case emptyFavorites
}

enum TrackRating: Equatable {
    case like
    case unlike

    var endpoint: String {
        switch self {
        case .like: "likes/tracks/add-multiple"
        case .unlike: "likes/tracks/remove"
        }
    }
}

final class YandexMusicClient {
    private let token: String

    init(token: String) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func fetchAccountStatus() async throws -> YandexAccountStatus {
        let url = URL(string: "https://api.music.yandex.net/account/status")!
        var request = authorizedRequest(url: url)
        request.httpMethod = "GET"

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response)

        let jsonObject = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = jsonObject?["result"] as? [String: Any]
        let account = result?["account"] as? [String: Any]

        return YandexAccountStatus(
            id: stringify(account?["uid"]),
            login: account?["login"] as? String,
            displayName: account?["displayName"] as? String
        )
    }

    func fetchMyWaveCandidates() async throws -> [TrackCandidate] {
        let stationURL = URL(string: "https://api.music.yandex.net/rotor/station/user:onyourwave/tracks?settings2=true")!
        var stationRequest = authorizedRequest(url: stationURL)
        stationRequest.httpMethod = "GET"

        let (stationData, stationResponse) = try await URLSession.shared.data(for: stationRequest)
        try validateHTTPResponse(stationResponse)

        let stationJSON = try JSONSerialization.jsonObject(with: stationData) as? [String: Any]
        let result = stationJSON?["result"] as? [String: Any]
        let sequence = result?["sequence"] as? [[String: Any]] ?? []

        let candidates = sequence.compactMap { item -> TrackCandidate? in
            guard let track = item["track"] as? [String: Any] else { return nil }
            return makeCandidate(from: track)
        }

        guard !candidates.isEmpty else {
            throw URLError(.cannotParseResponse)
        }

        return candidates
    }

    func fetchFavoriteTrackIDs(accountID: String) async throws -> [String] {
        guard let url = URL(string: "https://api.music.yandex.net/users/\(accountID)/likes/tracks?if-modified-since-revision=0") else {
            throw URLError(.badURL)
        }

        let (data, response) = try await URLSession.shared.data(for: authorizedRequest(url: url))
        try validateHTTPResponse(response)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = json?["result"] as? [String: Any]
        let library = result?["library"] as? [String: Any]
        guard let tracks = library?["tracks"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }

        var seenIDs = Set<String>()
        return tracks.compactMap { item in
            guard let id = stringify(item["id"]), !id.isEmpty, seenIDs.insert(id).inserted else {
                return nil
            }
            return id
        }
    }

    func setTrackRating(_ rating: TrackRating, trackID: String, accountID: String) async throws {
        guard let url = URL(string: "https://api.music.yandex.net/users/\(accountID)/\(rating.endpoint)") else {
            throw URLError(.badURL)
        }
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "track-ids", value: trackID)]
        var request = authorizedRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let result = json?["result"] as? [String: Any]
        guard let revision = result?["revision"], !(revision is NSNull) else {
            throw URLError(.cannotParseResponse)
        }
    }

    func fetchTrackMetadata(id: String) async throws -> TrackCandidate? {
        let url = URL(string: "https://api.music.yandex.net/tracks")!
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "track-ids", value: id),
            URLQueryItem(name: "with-positions", value: "true")
        ]
        var request = authorizedRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let tracks = json?["result"] as? [[String: Any]]
        guard let track = tracks?.first(where: { stringify($0["id"]) == id }) else { return nil }
        return makeCandidate(from: track)
    }

    private func makeCandidate(from track: [String: Any]) -> TrackCandidate? {
        guard let id = stringify(track["id"]), !id.isEmpty else { return nil }
        let artists = track["artists"] as? [[String: Any]] ?? []
        let artist = artists.compactMap { $0["name"] as? String }.joined(separator: ", ")
        return TrackCandidate(
            id: id,
            title: track["title"] as? String ?? "Без названия",
            artist: artist.isEmpty ? "Yandex Music" : artist
        )
    }

    func fetchDirectURL(trackId: String) async throws -> URL {
        guard let downloadInfoURL = URL(string: "https://api.music.yandex.net/tracks/\(trackId)/download-info") else {
            throw URLError(.badURL)
        }
        var downloadInfoRequest = authorizedRequest(url: downloadInfoURL)
        downloadInfoRequest.httpMethod = "GET"

        let (downloadInfoData, downloadInfoResponse) = try await URLSession.shared.data(for: downloadInfoRequest)
        try validateHTTPResponse(downloadInfoResponse)

        let downloadInfoObject = try JSONSerialization.jsonObject(with: downloadInfoData)
        let downloadInfoList: [[String: Any]]

        if let list = downloadInfoObject as? [[String: Any]] {
            downloadInfoList = list
        } else if let object = downloadInfoObject as? [String: Any],
                  let result = object["result"] as? [[String: Any]] {
            downloadInfoList = result
        } else {
            throw URLError(.cannotParseResponse)
        }

        let best = downloadInfoList
            .filter { ($0["codec"] as? String) == "mp3" }
            .max { left, right in
                let leftBitrate = left["bitrateInKbps"] as? Int ?? left["bitrate_in_kbps"] as? Int ?? 0
                let rightBitrate = right["bitrateInKbps"] as? Int ?? right["bitrate_in_kbps"] as? Int ?? 0
                return leftBitrate < rightBitrate
            } ?? downloadInfoList.first

        guard let best,
              let infoURLString = best["downloadInfoUrl"] as? String ?? best["download_info_url"] as? String,
              let infoURL = URL(string: infoURLString) else {
            throw URLError(.cannotParseResponse)
        }

        var infoRequest = URLRequest(url: infoURL)
        infoRequest.httpMethod = "GET"
        infoRequest.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        infoRequest.setValue("Yapleer/0.1", forHTTPHeaderField: "User-Agent")

        let (xmlData, xmlResponse) = try await URLSession.shared.data(for: infoRequest)
        try validateHTTPResponse(xmlResponse)

        let xml = try YandexDownloadXML.parse(data: xmlData)

        let sign = md5Hex("XGRlBW9FXlekgbPrRHuSiA" + String(xml.path.dropFirst()) + xml.s)

        let normalizedPath = xml.path.hasPrefix("/") ? xml.path : "/\(xml.path)"
        let directURLString = "https://\(xml.host)/get-mp3/\(sign)/\(xml.ts)\(normalizedPath)"

        guard let directURL = URL(string: directURLString) else {
            throw URLError(.badURL)
        }

        return directURL
    }

    private func authorizedRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("Yapleer/0.1", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func validateHTTPResponse(_ response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    private func stringify(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let int as Int:
            return String(int)
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private func md5Hex(_ value: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02hhx", $0) }.joined()
    }
}

@MainActor
final class FavoritesTrackSource {
    var excludedIDs: Set<String> = []

    private var accountID: String?
    private var shuffledIDs: [String] = []
    private var nextIndex = 0
    private let batchSize = 5

    init(accountID: String?) {
        self.accountID = accountID
    }

    func nextBatch(client: YandexMusicClient) async throws -> TrackCandidateBatch {
        let remainingTracks = takeBatch()
        if !remainingTracks.isEmpty {
            return TrackCandidateBatch(tracks: remainingTracks, startsNewCycle: false)
        }

        if accountID == nil {
            accountID = try await client.fetchAccountStatus().id
        }
        guard let accountID else { throw URLError(.cannotParseResponse) }

        let ids = try await client.fetchFavoriteTrackIDs(accountID: accountID)
        try Task.checkCancellation()
        shuffledIDs = ids.shuffled()
        nextIndex = 0
        let tracks = takeBatch()
        guard !tracks.isEmpty else { throw PlaybackSourceError.emptyFavorites }
        return TrackCandidateBatch(tracks: tracks, startsNewCycle: true)
    }

    private func takeBatch() -> [TrackCandidate] {
        var tracks: [TrackCandidate] = []
        while nextIndex < shuffledIDs.count, tracks.count < batchSize {
            let id = shuffledIDs[nextIndex]
            nextIndex += 1
            if !excludedIDs.contains(id) {
                tracks.append(TrackCandidate(id: id, title: nil, artist: nil))
            }
        }
        return tracks
    }
}

@MainActor
final class TrackSelectionQueue {
    typealias BatchLoader = @MainActor () async throws -> TrackCandidateBatch

    var excludedIDs: Set<String> = []

    private let historyLimit = 100
    private var recentIDs: [String] = []
    private var candidates: [TrackCandidate] = []
    private var lastQueuedTrackID: String?
    private var pendingBatch: Task<TrackCandidateBatch, Error>?

    func markPlayed(_ id: String, fromQueue: Bool = false) {
        if fromQueue {
            lastQueuedTrackID = id
        }
        recentIDs.removeAll { $0 == id }
        recentIDs.append(id)
        if recentIDs.count > historyLimit {
            recentIDs.removeFirst(recentIDs.count - historyLimit)
        }
    }

    func prepareIfNeeded(loadBatch: @escaping BatchLoader) {
        guard freshIndex == nil else { return }
        _ = prepareBatch(loadBatch: loadBatch)
    }

    func cancelPreparation() {
        pendingBatch?.cancel()
        pendingBatch = nil
    }

    func takeNext(loadBatch: @escaping BatchLoader) async throws -> TrackCandidate {
        if let freshIndex {
            return candidates.remove(at: freshIndex)
        }

        var repeats = candidates
        let requestLimit = candidates.allSatisfy { excludedIDs.contains($0.id) } ? 2 : 1
        for _ in 0..<requestLimit {
            let batch = prepareBatch(loadBatch: loadBatch)
            let result = await batch.result
            pendingBatch = nil
            try Task.checkCancellation()

            switch result {
            case .success(let batch):
                candidates = batch.tracks.filter { !excludedIDs.contains($0.id) }
                if batch.startsNewCycle {
                    recentIDs.removeAll()
                    repeats.removeAll()
                    if candidates.count > 1, candidates[0].id == lastQueuedTrackID {
                        candidates.swapAt(0, 1)
                    }
                }
                if let freshIndex {
                    return candidates.remove(at: freshIndex)
                }
                repeats.append(contentsOf: candidates)
            case .failure(let error):
                if error is PlaybackSourceError {
                    throw error
                }
                if let track = takeOldestRepeat(from: repeats) {
                    return track
                }
                throw error
            }
        }

        guard let track = takeOldestRepeat(from: repeats) else {
            throw URLError(.cannotParseResponse)
        }
        return track
    }

    private var freshIndex: Int? {
        candidates.firstIndex { !excludedIDs.contains($0.id) && !recentIDs.contains($0.id) }
    }

    private func prepareBatch(loadBatch: @escaping BatchLoader) -> Task<TrackCandidateBatch, Error> {
        if let pendingBatch {
            return pendingBatch
        }
        let task = Task { try await loadBatch() }
        pendingBatch = task
        return task
    }

    private func takeOldestRepeat(from tracks: [TrackCandidate]) -> TrackCandidate? {
        for id in recentIDs where !excludedIDs.contains(id) {
            if let track = tracks.first(where: { $0.id == id }) {
                candidates.removeAll { $0.id == id }
                return track
            }
        }
        return nil
    }
}

struct YandexDownloadXML {
    let host: String
    let path: String
    let ts: String
    let s: String

    static func parse(data: Data) throws -> YandexDownloadXML {
        guard let xml = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotParseResponse)
        }

        guard let host = extractTag("host", from: xml),
              let path = extractTag("path", from: xml),
              let ts = extractTag("ts", from: xml),
              let s = extractTag("s", from: xml) else {
            throw URLError(.cannotParseResponse)
        }

        return YandexDownloadXML(host: host, path: path, ts: ts, s: s)
    }

    private static func extractTag(_ tag: String, from xml: String) -> String? {
        guard let startRange = xml.range(of: "<\(tag)>") else {
            return nil
        }

        guard let endRange = xml.range(of: "</\(tag)>", range: startRange.upperBound..<xml.endIndex) else {
            return nil
        }

        let rawValue = String(xml[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return rawValue
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}
