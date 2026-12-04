//
//  ContentView.swift
//  Yapleer
//
//  Created by SITIS on 6/25/26.
//

import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var authState: AuthState
    @State private var isSavingTrack = false
    @State private var ratingError: String?

    private var currentTrackIsLiked: Bool? {
        guard let id = player.currentTrackID else { return nil }
        return authState.likedTrackIDs?.contains(id)
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Button {
                    Task {
                        await player.switchMode()
                    }
                } label: {
                    Image(systemName: player.playbackSymbol)
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                        .frame(width: 20)
                }
                .buttonStyle(.plain)
                .help(player.modeSwitchHint)
                .accessibilityLabel(Text(player.modeSwitchHint))

                VStack(alignment: .leading, spacing: 2) {
                    Text(player.trackArtist)
                        .font(.headline)
                        .lineLimit(1)

                    Text(player.trackTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    player.resetPlayback()
                    authState.logout()
                } label: {
                    Image(systemName: "door.left.hand.open")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Войти заново")

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Закрыть Yapleer")
            }

            Divider()

            HStack(spacing: 24) {
                likeButton

                Button {
                    player.previous()
                } label: {
                    Image(systemName: "backward.fill")
                }

                Button {
                    Task {
                        await player.togglePlayPause()
                    }
                } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 34))
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        await player.next()
                    }
                } label: {
                    Image(systemName: "forward.fill")
                }

                Button {
                    Task {
                        await saveCurrentTrack()
                    }
                } label: {
                    Image(systemName: isSavingTrack ? "checkmark" : "square.and.arrow.down")
                        .foregroundStyle(.secondary)
                }
                .help("Сохранить текущий трек")
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(width: 320)
        .overlay(alignment: .bottomLeading) {
            if player.isProcessingPlayback {
                Text("processing.....")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 16)
                    .padding(.bottom, 3)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let ratingError {
                Text(ratingError)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 16)
                    .padding(.bottom, 3)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: player.currentTrackFileURL, initial: true) { _, fileURL in
            ratingError = nil
            guard fileURL != nil else { return }
            Task { await authState.refreshTrackLikesIfNeeded() }
        }
        .onAppear {
            if player.currentTrackID != nil {
                Task { await authState.refreshTrackLikesIfNeeded(force: true) }
            }
        }
    }

    private var likeButton: some View {
        let hint = currentTrackIsLiked == true ? "Убрать из «Мне нравится»" : "Добавить в «Мне нравится»"
        return Button {
            guard let id = player.currentTrackID, let fileURL = player.currentTrackFileURL,
                  let isLiked = currentTrackIsLiked else { return }
            submitRating(isLiked ? .unlike : .like, trackID: id, fileURL: fileURL)
        } label: {
            Image(systemName: currentTrackIsLiked == true ? "heart.fill" : "heart")
                .foregroundStyle(.secondary)
                .opacity(currentTrackIsLiked == nil ? 0.45 : 1)
        }
        .disabled(currentTrackIsLiked == nil || authState.isUpdatingTrackRating)
        .help(hint)
        .accessibilityLabel(Text(hint))
    }

    private func submitRating(_ rating: TrackRating, trackID: String, fileURL: URL) {
        let token = authState.yandexToken
        ratingError = nil
        Task {
            do {
                guard try await authState.setTrackRating(rating, trackID: trackID),
                      authState.yandexToken == token else { return }
                player.applyTrackRating(rating, id: trackID)
                await authState.refreshTrackLikesIfNeeded()
            } catch {
                guard authState.yandexToken == token, player.currentTrackFileURL == fileURL else { return }
                ratingError = "Не удалось изменить лайк"
            }
        }
    }

    @MainActor
    private func saveCurrentTrack() async {
        isSavingTrack = true
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                isSavingTrack = false
            }
        }

        await player.saveCurrentTrack()
    }
}

#Preview {
    let authState = AuthState()
    ContentView()
        .environmentObject(PlayerService(authState: authState))
        .environmentObject(authState)
}
