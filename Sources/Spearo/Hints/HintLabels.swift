/// Labels for click hints, and matching what the user types against them.
/// Pure Swift (no AppKit) so it can be unit-tested.
enum HintLabels {
    /// Home row first, then the top row, then the bottom row, so the shortest labels are the easiest to type.
    static let defaultAlphabet = Array("fjdkslaghrueiwoqptyvmcxbnz")

    /// `count` distinct labels, none a prefix of another (so a label is selected the moment it is
    /// typed), as short as possible. Single characters come first, so earlier elements get the shortest
    /// labels; longer labels start with the least convenient characters.
    static func generate(count: Int, alphabet: [Character] = defaultAlphabet) -> [String] {
        guard count > 0, alphabet.count > 1 else { return [] }
        var labels = alphabet.map { String($0) }
        while labels.count < count {
            // Turn the least convenient of the shortest labels into a prefix for a new set of labels.
            let shortest = labels.lazy.map(\.count).min() ?? 0
            guard let index = labels.lastIndex(where: { $0.count == shortest }) else { break }
            let prefix = labels.remove(at: index)
            labels.append(contentsOf: alphabet.map { prefix + String($0) })
        }
        return Array(labels.prefix(count))
    }
}

/// Tracks the characters typed so far against a set of prefix-free labels.
struct HintMatcher {
    enum Result: Equatable {
        /// The typed characters are a prefix of more than one label.
        case narrowed
        /// The typed characters spell out the label at this index.
        case selected(Int)
        /// No label continues with this character; nothing changed.
        case rejected
    }

    let labels: [String]
    private(set) var typed = ""

    init(labels: [String]) {
        self.labels = labels
    }

    mutating func type(_ character: Character) -> Result {
        let candidate = typed + character.lowercased()
        if let index = labels.firstIndex(of: candidate) {
            typed = candidate
            return .selected(index)
        }
        guard labels.contains(where: { $0.hasPrefix(candidate) }) else { return .rejected }
        typed = candidate
        return .narrowed
    }

    mutating func deleteBackward() {
        if !typed.isEmpty { typed.removeLast() }
    }

    func matches(_ index: Int) -> Bool {
        labels[index].hasPrefix(typed)
    }
}
