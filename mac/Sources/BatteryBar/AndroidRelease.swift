import CryptoKit
import Foundation

/// The Android build this Mac hands out, so the phone and tablet can update themselves without
/// a cable or Wireless debugging. `BatteryBarAndroid/publish.sh` puts it in
/// ~/Library/Application Support/Batron/Android (the APK, then release.json with its version).
/// It's listed in every status reply as "android" and served at GET /apk; a phone with an older
/// version downloads it on Wi‑Fi and installs it. Android only accepts it when it's signed with
/// the same key as the app already installed, so this can't be used to push some other app.
@MainActor
enum AndroidRelease {
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Batron/Android", isDirectory: true)
    }
    static var apkURL: URL { folder.appendingPathComponent("Batron-android.apk") }
    static var infoURL: URL { folder.appendingPathComponent("release.json") }

    private struct Info: Decodable {
        let versionCode: Int
        let versionName: String
    }

    /// Hashing 6 MB on every sync would be wasteful: redone only when the files change.
    private static var cache: (stamp: String, wire: WireAndroid)?

    /// What's on offer, or nil when nothing is published (or the files don't add up).
    static func current() -> WireAndroid? {
        let files = FileManager.default
        guard let apkAttributes = try? files.attributesOfItem(atPath: apkURL.path),
              let infoAttributes = try? files.attributesOfItem(atPath: infoURL.path),
              let size = apkAttributes[.size] as? Int, size > 0,
              let apkDate = apkAttributes[.modificationDate] as? Date,
              let infoDate = infoAttributes[.modificationDate] as? Date else {
            cache = nil
            return nil
        }
        let stamp = "\(size)|\(apkDate.timeIntervalSince1970)|\(infoDate.timeIntervalSince1970)"
        if let cache, cache.stamp == stamp { return cache.wire }

        guard let infoData = try? Data(contentsOf: infoURL),
              let info = try? JSONDecoder().decode(Info.self, from: infoData), info.versionCode > 0,
              let apk = try? Data(contentsOf: apkURL) else {
            cache = nil
            return nil
        }
        let sha256 = SHA256.hash(data: apk).map { String(format: "%02x", $0) }.joined()
        let wire = WireAndroid(versionCode: info.versionCode, versionName: info.versionName,
                               sha256: sha256, size: apk.count)
        cache = (stamp, wire)
        return wire
    }

    /// The APK for GET /apk (only while it's on offer).
    static func apk() -> Data? {
        guard current() != nil else { return nil }
        return try? Data(contentsOf: apkURL)
    }
}
