//
//  PlayerService.swift
//  Yapleer
//
//  Created by SITIS on 6/25/26.
//

import Foundation
import AVFoundation
import Combine

@MainActor
final class PlayerService: ObservableObject {
    let authState: AuthState

    @Published var isPlaying = false
    @Published var trackTitle = "Моя волна"
    @Published var trackArtist = "Яндекс Музыка"
    @Published private(set) var isProcessingPlayback = false
    @Published private(set) var currentTrackID: String?
    @Published private var mode = Mode.wave

    private enum Mode: Equatable {
        case wave
        case favorites

        var title: String { self == .wave ? "Моя волна" : "Мне нравится" }
        var symbol: String { self == .wave ? "flame" : "star" }
        var other: Mode { self == .wave ? .favorites : .wave }
    }

    var playbackSymbol: String { isPlaying ? "\(mode.symbol).fill" : mode.symbol }
    var modeSwitchHint: String { "Переключить на «\(mode.other.title)»" }
    var currentTrackFileURL: URL? {
        guard currentTrackID != nil, let currentCacheIndex else { return nil }
        return trackCache[currentCacheIndex].fileURL
    }

    private struct CachedTrack {
        let id: String
        var title: String
        var artist: String
        let fileURL: URL
    }

    private var player: AVPlayer?
    private var trackCache: [CachedTrack] = []
    private var currentCacheIndex: Int?
    private var endObserver: NSObjectProtocol?
    private var trackSelection = TrackSelectionQueue()
    private var advanceTask: Task<Void, Never>?
    private var playbackOperationID: UUID?
    private var favoritesSource: FavoritesTrackSource?
    private var removedFavorites: Set<String> = []
    private var metadataUpdates: [URL: Task<Void, Never>] = [:]

    private let maxCachedTracks = 6
    private let previousRestartThresholdSeconds: Double = 5
    private let trackFileStore = TrackFileStore.shared

    deinit {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }

        let cachedURLs = trackCache.map(\.fileURL)
        for url in cachedURLs {
            try? FileManager.default.removeItem(at: url)
        }
    }

    init(authState: AuthState) {
        self.authState = authState
        trackFileStore.cleanOldCachedTracks()
        NowPlayingService.shared.configure()
        RemoteCommandService.shared.configure(playerService: self)
        updateNowPlaying(isPlaying: false)
    }

    func togglePlayPause() async {
        guard playbackOperationID == nil else { return }
        if isPlaying {
            pause()
            return
        }

        let token = authState.yandexToken
        if !token.isEmpty && player == nil {
            await advanceTrack(token: token)
            return
        }

        resumePlayback()
    }

    func play() {
        guard let player else {
            return
        }

        player.play()
        isPlaying = true
        updateNowPlaying(isPlaying: true)
    }

    func pause() {
        player?.pause()
        isPlaying = false
        updateNowPlaying(isPlaying: false)
    }

    func next() async {
        let token = authState.yandexToken
        if token.isEmpty {
            restartCurrentTrack()
            return
        }

        await advanceTrack(token: token)
    }

    func previous() {
        guard playbackOperationID == nil else { return }

        guard !shouldRestartCurrentTrackOnPreviousPress(),
              let currentCacheIndex,
              trackCache.indices.contains(currentCacheIndex - 1) else {
            restartCurrentTrack()
            return
        }

        guard let operation = beginPlaybackOperation(showIndicator: true) else { return }
        defer { finishPlaybackOperation(operation) }

        let previousIndex = currentCacheIndex - 1
        guard playCachedTrack(at: previousIndex) else { return }
        play()
        if mode == .wave, !authState.yandexToken.isEmpty {
            trackSelection.markPlayed(trackCache[previousIndex].id)
        }
    }

    func switchMode() async {
        let token = authState.yandexToken
        guard !token.isEmpty else { return }
        setMode(mode.other, accountID: authState.accountID)
        await advanceTrack(token: token)
    }

    func resetPlayback() {
        setMode(.wave, accountID: nil)
    }

    func applyTrackRating(_ rating: TrackRating, id: String) {
        guard mode == .favorites else { return }
        if rating == .like {
            removedFavorites.remove(id)
        } else {
            removedFavorites.insert(id)
        }
        trackSelection.excludedIDs = removedFavorites
        favoritesSource?.excludedIDs = removedFavorites
    }

    private func setMode(_ newMode: Mode, accountID: String?) {
        advanceTask?.cancel()
        advanceTask = nil
        if let playbackOperationID {
            finishPlaybackOperation(playbackOperationID)
        }
        trackSelection.cancelPreparation()
        trackSelection = TrackSelectionQueue()
        removedFavorites.removeAll()
        favoritesSource = newMode == .favorites ? FavoritesTrackSource(accountID: accountID) : nil
        stopPlayer()
        trackCache.forEach { deleteCachedTrack($0.fileURL) }
        trackCache.removeAll()
        currentCacheIndex = nil
        mode = newMode
        trackTitle = newMode.title
        trackArtist = "Яндекс Музыка"
        updateNowPlaying(isPlaying: false)
    }

    private func stopPlayer() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        currentTrackID = nil
        isPlaying = false
    }

    func saveCurrentTrack() async {
        guard let currentCacheIndex,
              trackCache.indices.contains(currentCacheIndex) else {
            return
        }

        let cachedTrack = trackCache[currentCacheIndex]

        do {
            try await trackFileStore.saveTrackToUserFolder(
                fileURL: cachedTrack.fileURL,
                artist: cachedTrack.artist,
                title: cachedTrack.title
            )
        } catch {
            return
        }
    }

    private func observeCurrentTrackEnd() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }

        guard let currentItem = player?.currentItem else {
            return
        }
        let itemID = ObjectIdentifier(currentItem)

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let activeItem = self.player?.currentItem,
                      ObjectIdentifier(activeItem) == itemID else { return }
                await self.playNextAfterCurrentTrackEnded()
            }
        }
    }

    private func playNextAfterCurrentTrackEnded() async {
        let token = authState.yandexToken
        guard !token.isEmpty else {
            restartCurrentTrack(showIndicator: false)
            return
        }

        await advanceTrack(token: token, showIndicator: false)
    }

    private func resumePlayback() {
        guard player != nil, let operation = beginPlaybackOperation(showIndicator: true) else { return }
        defer { finishPlaybackOperation(operation) }
        play()
    }

    private func beginPlaybackOperation(showIndicator: Bool) -> UUID? {
        guard playbackOperationID == nil else { return nil }
        let operation = UUID()
        playbackOperationID = operation
        isProcessingPlayback = showIndicator
        return operation
    }

    private func finishPlaybackOperation(_ operation: UUID) {
        guard playbackOperationID == operation else { return }
        playbackOperationID = nil
        isProcessingPlayback = false
    }

    private func restartCurrentTrack(showIndicator: Bool = true) {
        guard let player, let operation = beginPlaybackOperation(showIndicator: showIndicator) else { return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.playbackOperationID == operation else { return }
                defer { self.finishPlaybackOperation(operation) }
                if finished {
                    self.play()
                }
            }
        }
    }

    private func advanceTrack(token: String, showIndicator: Bool = true) async {
        if advanceTask != nil {
            if showIndicator, !isProcessingPlayback {
                isProcessingPlayback = true
            }
            return
        }
        guard let operation = beginPlaybackOperation(showIndicator: showIndicator) else { return }

        let selection = trackSelection
        let favorites = favoritesSource
        let task = Task {
            await loadAndPlayTrack(token: token, selection: selection, favorites: favorites)
        }
        advanceTask = task
        await task.value
        if playbackOperationID == operation {
            advanceTask = nil
            finishPlaybackOperation(operation)
        }
    }

    private func loadAndPlayTrack(
        token: String, selection: TrackSelectionQueue, favorites: FavoritesTrackSource?, retryExcluded: Bool = true
    ) async {
        let client = YandexMusicClient(token: token)
        let loadBatch: TrackSelectionQueue.BatchLoader = {
            if let favorites {
                return try await favorites.nextBatch(client: client)
            }
            let tracks = try await client.fetchMyWaveCandidates()
            return TrackCandidateBatch(tracks: tracks, startsNewCycle: false)
        }

        var metadataRequest: Task<TrackCandidate?, Never>?
        defer { metadataRequest?.cancel() }

        do {
            let track = try await selection.takeNext(loadBatch: loadBatch)
            try Task.checkCancellation()
            if track.title == nil {
                metadataRequest = Task { try? await client.fetchTrackMetadata(id: track.id) }
            }
            let directURL = try await client.fetchDirectURL(trackId: track.id)
            try Task.checkCancellation()
            let localURL = try await downloadAudioFile(from: directURL)
            guard !Task.isCancelled, trackSelection === selection else {
                trackFileStore.deleteCachedTrack(localURL)
                return
            }
            if selection.excludedIDs.contains(track.id) {
                trackFileStore.deleteCachedTrack(localURL)
                metadataRequest?.cancel()
                if retryExcluded {
                    await loadAndPlayTrack(token: token, selection: selection, favorites: favorites, retryExcluded: false)
                }
                return
            }

            let cachedTrack = CachedTrack(
                id: track.id,
                title: track.title ?? "Трек \(track.id)",
                artist: track.artist ?? "Мне нравится",
                fileURL: localURL
            )

            appendCachedTrack(cachedTrack)
            playCachedTrack(at: trackCache.count - 1)
            play()
            selection.markPlayed(track.id, fromQueue: true)
            selection.prepareIfNeeded(loadBatch: loadBatch)
            if let request = metadataRequest {
                updateTrackMetadata(from: request, fileURL: localURL)
                metadataRequest = nil
            }
        } catch PlaybackSourceError.emptyFavorites {
            guard !Task.isCancelled, trackSelection === selection else { return }
            stopPlayer()
            currentCacheIndex = nil
            trackTitle = "Нет понравившихся треков"
            trackArtist = "Мне нравится"
            updateNowPlaying(isPlaying: false)
        } catch {
            guard !Task.isCancelled, trackSelection === selection, favorites != nil else { return }
            if player == nil {
                trackTitle = "Не удалось загрузить трек"
            }
            if player?.rate == 0 {
                pause()
            }
        }
    }

    private func updateTrackMetadata(from request: Task<TrackCandidate?, Never>, fileURL: URL) {
        metadataUpdates[fileURL] = Task { [weak self] in
            let track = await withTaskCancellationHandler {
                await request.value
            } onCancel: {
                request.cancel()
            }

            guard let self, !Task.isCancelled else { return }
            self.metadataUpdates[fileURL] = nil
            guard let track, let index = self.trackCache.firstIndex(where: { $0.fileURL == fileURL }) else { return }
            self.trackCache[index].title = track.title ?? self.trackCache[index].title
            self.trackCache[index].artist = track.artist ?? self.trackCache[index].artist
            guard self.currentCacheIndex == index else { return }
            self.trackTitle = self.trackCache[index].title
            self.trackArtist = self.trackCache[index].artist
            self.updateNowPlaying(isPlaying: self.isPlaying)
        }
    }

    private func deleteCachedTrack(_ fileURL: URL) {
        metadataUpdates.removeValue(forKey: fileURL)?.cancel()
        trackFileStore.deleteCachedTrack(fileURL)
    }

    private func appendCachedTrack(_ cachedTrack: CachedTrack) {
        if let currentCacheIndex, currentCacheIndex < trackCache.count - 1 {
            let removedForwardTracks = trackCache[(currentCacheIndex + 1)...]
            removedForwardTracks.forEach { deleteCachedTrack($0.fileURL) }
            trackCache.removeSubrange((currentCacheIndex + 1)..<trackCache.count)
        }

        trackCache.append(cachedTrack)

        while trackCache.count > maxCachedTracks {
            let removedTrack = trackCache.removeFirst()
            deleteCachedTrack(removedTrack.fileURL)

            if let currentCacheIndex {
                self.currentCacheIndex = max(currentCacheIndex - 1, 0)
            }
        }
    }

    @discardableResult
    private func playCachedTrack(at index: Int) -> Bool {
        guard trackCache.indices.contains(index) else {
            return false
        }

        let cachedTrack = trackCache[index]
        player?.pause()
        player = AVPlayer(url: cachedTrack.fileURL)
        currentCacheIndex = index
        currentTrackID = cachedTrack.id
        trackTitle = cachedTrack.title
        trackArtist = cachedTrack.artist
        observeCurrentTrackEnd()
        updateNowPlaying(isPlaying: false)
        return true
    }

    private func shouldRestartCurrentTrackOnPreviousPress() -> Bool {
        guard let player else {
            return false
        }

        return player.currentTime().seconds > previousRestartThresholdSeconds
    }

    private func downloadAudioFile(from url: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Yapleer/0.1", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        try Task.checkCancellation()
        let fileURL = trackFileStore.makeCachedTrackURL()
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func updateNowPlaying(isPlaying: Bool) {
        NowPlayingService.shared.update(
            title: trackTitle,
            artist: trackArtist,
            isPlaying: isPlaying
        )
    }
}
