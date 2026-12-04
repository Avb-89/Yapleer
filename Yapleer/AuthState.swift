//
//  AuthState.swift
//  Yapleer
//
//  Created by SITIS on 6/30/26.
//

import Foundation
import Combine

@MainActor
final class AuthState: ObservableObject {
    enum Status: Equatable {
        case checking
        case unauthenticated
        case authenticated
        case failed(String)
    }

    @Published private(set) var status: Status = .checking
    @Published private(set) var yandexToken = ""
    @Published private(set) var accountTitle = ""
    @Published private(set) var likedTrackIDs: Set<String>?
    @Published private(set) var isUpdatingTrackRating = false
    private(set) var accountID: String?

    private let keychain = KeychainService.shared
    private var tokenAwaitingValidation: String?
    private var ratingSession = UUID()
    private var likesRequestID: UUID?
    private var lastLikesRefresh: Date?

    init() {
        Task {
            await loadSavedToken()
        }
    }

    private func loadSavedToken() async {
        do {
            guard let token = try keychain.readYandexToken(), !token.isEmpty else {
                status = .unauthenticated
                return
            }

            tokenAwaitingValidation = token
            await retryLogin()
        } catch {
            status = .unauthenticated
            print("AuthState load saved token failed:", error)
        }
    }

    func saveTokenAndLogin(_ token: String) async {
        do {
            try keychain.saveYandexToken(token)
        } catch {
            status = .failed(error.localizedDescription)
            print("AuthState save token failed:", error)
            return
        }

        tokenAwaitingValidation = token
        await retryLogin()
    }

    func retryLogin() async {
        guard let token = tokenAwaitingValidation else {
            status = .unauthenticated
            return
        }

        do {
            try await validateAndSetToken(token)
        } catch {
            guard tokenAwaitingValidation == token else { return }
            status = .failed(error.localizedDescription)
            print("AuthState validate token failed:", error)
        }
    }

    func logout() {
        yandexToken = ""
        tokenAwaitingValidation = nil
        accountTitle = ""
        accountID = nil
        resetTrackRatings()

        do {
            try keychain.deleteYandexToken()
        } catch {
            print("AuthState delete token failed:", error)
        }

        status = .unauthenticated
    }

    func refreshTrackLikesIfNeeded(force: Bool = false) async {
        let token = yandexToken
        guard !token.isEmpty, !isUpdatingTrackRating, likesRequestID == nil,
              force || (lastLikesRefresh.map { Date().timeIntervalSince($0) >= 300 } ?? true) else { return }

        let requestID = UUID()
        likesRequestID = requestID
        defer {
            if likesRequestID == requestID { likesRequestID = nil }
        }

        do {
            let client = YandexMusicClient(token: token)
            let account = try await ratingAccountID(client: client)
            let ids = try await client.fetchFavoriteTrackIDs(accountID: account)
            guard likesRequestID == requestID, yandexToken == token else { return }
            likedTrackIDs = Set(ids)
            lastLikesRefresh = Date()
        } catch {
            return
        }
    }

    func setTrackRating(_ rating: TrackRating, trackID: String) async throws -> Bool {
        let token = yandexToken
        guard !token.isEmpty, !isUpdatingTrackRating else { return false }
        let session = ratingSession
        likesRequestID = nil
        isUpdatingTrackRating = true
        defer {
            if ratingSession == session { isUpdatingTrackRating = false }
        }

        let client = YandexMusicClient(token: token)
        let account = try await ratingAccountID(client: client)
        guard ratingSession == session, yandexToken == token else { return false }
        try await client.setTrackRating(rating, trackID: trackID, accountID: account)
        guard ratingSession == session, yandexToken == token else { return false }

        if rating == .like {
            likedTrackIDs?.insert(trackID)
        } else {
            likedTrackIDs?.remove(trackID)
        }
        return true
    }

    private func ratingAccountID(client: YandexMusicClient) async throws -> String {
        if let accountID { return accountID }
        guard let id = try await client.fetchAccountStatus().id else {
            throw URLError(.cannotParseResponse)
        }
        return id
    }

    private func resetTrackRatings() {
        ratingSession = UUID()
        likesRequestID = nil
        lastLikesRefresh = nil
        likedTrackIDs = nil
        isUpdatingTrackRating = false
    }

    private func validateAndSetToken(_ token: String) async throws {
        status = .checking

        let account = try await YandexMusicClient(token: token).fetchAccountStatus()
        guard tokenAwaitingValidation == token else { return }
        tokenAwaitingValidation = nil
        if yandexToken != token { resetTrackRatings() }
        accountID = account.id
        yandexToken = token
        accountTitle = account.displayName ?? account.login ?? "Яндекс Музыка"
        status = .authenticated
    }
}
