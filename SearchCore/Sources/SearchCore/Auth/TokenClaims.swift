import Foundation

/// Reads account details from what a token response actually carries: an `id_token`, a JWT-shaped
/// access token (payload decoded without verification, for display only), and any `name` /
/// `email` / `picture` fields on the response itself or a nested `user` object. Opaque tokens and
/// missing claims simply yield nils.
enum TokenClaims {
    static func profile(_ response: OAuthTokenResponse) -> StoredProfile {
        let sources: [[String: JSON]] = [
            string(response.raw, "id_token").flatMap(jwtPayload),
            jwtPayload(response.accessToken),
            response.raw,
            response.raw["user"]?.object,
        ].compactMap { $0 }
        return StoredProfile(
            displayName: sources.lazy.compactMap(displayName).first,
            email: sources.lazy.compactMap { claims in string(claims, "email").flatMap { $0.contains("@") ? $0 : nil } }.first,
            avatarUrl: sources.lazy.compactMap { claims -> String? in
                let url = ["picture", "avatar_url", "image"].lazy.compactMap { string(claims, $0) }.first
                return url.flatMap { $0.hasPrefix("https://") ? $0 : nil }
            }.first
        )
    }

    /// The decoded payload of a compact JWS, or nil for anything that is not one.
    static func jwtPayload(_ token: String) -> [String: JSON]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = Pkce.decodeBase64URL(String(parts[1])) else { return nil }
        return (try? JSON(data: data))?.object
    }

    private static func displayName(_ claims: [String: JSON]) -> String? {
        if let name = string(claims, "name") { return name }
        let given = [string(claims, "given_name"), string(claims, "family_name")].compactMap { $0 }.joined(separator: " ")
        if !given.isEmpty { return given }
        return ["nickname", "preferred_username"].lazy.compactMap { string(claims, $0) }.first { !$0.contains("@") }
    }

    /// A string claim, trimmed; nil when missing, empty or not a string.
    private static func string(_ claims: [String: JSON], _ name: String) -> String? {
        claims[name]?.nonEmptyString
    }
}
