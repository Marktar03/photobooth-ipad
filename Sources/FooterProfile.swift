import Foundation

/// Cosa compare in fondo alla striscia, a sinistra della data.
/// Per un nuovo evento basta aggiungere un caso qui e il suo disegno in StripRenderer.
enum FooterProfile: String, CaseIterable, Identifiable {
    case initials
    case dateTime

    var id: String { rawValue }

    var name: String {
        switch self {
        case .initials: return "M&M"
        case .dateTime: return "Data e Ora"
        }
    }

    static var selected: FooterProfile {
        get { UserDefaults.standard.string(forKey: "profile").flatMap(FooterProfile.init) ?? .initials }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "profile") }
    }

    // MARK: Profilo di ogni striscia salvata, per ristamparla uguale

    private static let savedKey = "stripProfiles"

    func remember(for stripID: String) {
        var all = UserDefaults.standard.dictionary(forKey: Self.savedKey) as? [String: String] ?? [:]
        all[stripID] = rawValue
        UserDefaults.standard.set(all, forKey: Self.savedKey)
    }

    /// Le strisce fatte prima dei profili avevano "M&M".
    static func saved(for stripID: String) -> FooterProfile {
        let all = UserDefaults.standard.dictionary(forKey: savedKey) as? [String: String]
        return all?[stripID].flatMap(FooterProfile.init) ?? .initials
    }
}
