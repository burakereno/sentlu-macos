import Foundation
import Observation

/// Branding and plan information last reported by signed-in Workspace accounts.
@MainActor
@Observable
final class LicenseManager {
	private enum Keys {
		static let servers = "license.servers"
		static let brands = "license.brands"
		static let brandOwner = "license.brandOwner"
	}

	private(set) var licensedAccounts: Set<String>
	private var brands: [String: String]
	private var brandOwner: String?

	var isPro: Bool { !licensedAccounts.isEmpty }
	var brandName: String? {
		if let owner = brandOwner, licensedAccounts.contains(owner), let name = brands[owner] { return name }
		return licensedAccounts.sorted().lazy.compactMap { self.brands[$0] }.first
	}

	init() {
		let defaults = UserDefaults.standard
		licensedAccounts = Set(defaults.stringArray(forKey: Keys.servers) ?? [])
		brands = defaults.dictionary(forKey: Keys.brands) as? [String: String] ?? [:]
		brandOwner = defaults.string(forKey: Keys.brandOwner)
	}

	/// Records whether an account's server has an active license, and the app name it brands with.
	/// Remembered across launches so an offline start still knows.
	func setServerLicensed(_ licensed: Bool, accountID: String, brandName: String? = nil) {
		if licensed {
			licensedAccounts.insert(accountID)
			if let brandName, !brandName.isEmpty { brands[accountID] = brandName }
			if brandOwner == nil || !licensedAccounts.contains(brandOwner!) { brandOwner = accountID }
		} else {
			licensedAccounts.remove(accountID)
			brands[accountID] = nil
			if brandOwner == accountID { brandOwner = licensedAccounts.sorted().first }
		}
		persist()
	}

	/// Drops accounts that are no longer signed in. The app deactivates once none is left licensed.
	func retain(accountIDs: [String]) {
		let kept = licensedAccounts.intersection(accountIDs)
		guard kept != licensedAccounts else { return }
		licensedAccounts = kept
		brands = brands.filter { kept.contains($0.key) }
		if let owner = brandOwner, !kept.contains(owner) { brandOwner = kept.sorted().first }
		persist()
	}

	private func persist() {
		let defaults = UserDefaults.standard
		defaults.set(Array(licensedAccounts), forKey: Keys.servers)
		defaults.set(brands, forKey: Keys.brands)
		defaults.set(brandOwner, forKey: Keys.brandOwner)
	}

}
