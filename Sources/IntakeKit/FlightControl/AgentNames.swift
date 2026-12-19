import Foundation

/// The names Flight Deck gives the agents it starts: two words, like `CopperDuck`.
///
/// br records claims by name, so a name is never reused: a recycled one would make a dead agent's
/// in-progress task look live. The caller says which names are taken.
public enum AgentNames {
    static let first = [
        "Amber", "Autumn", "Azure", "Bold", "Brave", "Brick", "Bright", "Bronze", "Calm", "Cedar",
        "Cerulean", "Chrome", "Clear", "Cobalt", "Copper", "Coral", "Cosmic", "Crimson", "Crystal", "Dawn",
        "Deep", "Desert", "Dusty", "Early", "Ember", "Emerald", "Fair", "Fern", "Flint", "Frosty",
        "Gentle", "Gilded", "Golden", "Grand", "Granite", "Green", "Happy", "Hazel", "Hidden", "Indigo",
        "Iron", "Ivory", "Jade", "Keen", "Kind", "Lavender", "Lilac", "Lively", "Lucky", "Lunar",
        "Maple", "Marble", "Mellow", "Merry", "Misty", "Mossy", "Navy", "Noble", "Northern", "Ochre",
        "Olive", "Onyx", "Opal", "Pearl", "Plum", "Polar", "Proud", "Quick", "Quiet", "Rapid",
        "Red", "Royal", "Ruby", "Rustic", "Sable", "Sandy", "Scarlet", "Silent", "Silver", "Solar",
        "Steady", "Stone", "Sunny", "Swift", "Teal", "Topaz", "Tranquil", "Umber", "Velvet", "Verdant",
        "Violet", "Vivid", "Warm", "Wild", "Windy", "Winter", "Wise", "Witty", "Woolen", "Zesty",
    ]

    static let second = [
        "Aspen", "Badger", "Beacon", "Bear", "Beaver", "Birch", "Bison", "Bridge", "Brook", "Canyon",
        "Castle", "Cliff", "Cloud", "Comet", "Condor", "Cove", "Coyote", "Crane", "Creek", "Cricket",
        "Deer", "Dolphin", "Dove", "Dragon", "Duck", "Eagle", "Egret", "Elk", "Falcon", "Finch",
        "Fjord", "Forest", "Fox", "Gecko", "Glacier", "Glen", "Goose", "Grove", "Gull", "Harbor",
        "Hare", "Hawk", "Heron", "Hill", "Horse", "Ibis", "Island", "Jaguar", "Jay", "Kestrel",
        "Lagoon", "Lake", "Lantern", "Lark", "Lemur", "Lion", "Llama", "Lynx", "Magpie", "Marsh",
        "Marten", "Meadow", "Mesa", "Mole", "Moose", "Mountain", "Newt", "Oak", "Orca", "Osprey",
        "Otter", "Owl", "Panda", "Panther", "Pelican", "Pine", "Pond", "Puffin", "Quail", "Rabbit",
        "Raven", "Reef", "Ridge", "River", "Robin", "Salmon", "Seal", "Shore", "Sparrow", "Spruce",
        "Stork", "Swan", "Tiger", "Trout", "Turtle", "Valley", "Walrus", "Willow", "Wolf", "Wren",
    ]

    /// Every name with no number.
    static let pairs = first.flatMap { a in second.map { a + $0 } }
    private static let known = Set(pairs)

    /// Whether `name` is one of these, with or without a number: both words of it. Either alone is a word
    /// like any other, and can be a client's.
    public static func isOne(_ name: String) -> Bool {
        let pair = name.prefix { !$0.isNumber }, number = name.dropFirst(pair.count)
        return known.contains(String(pair)) && number.count < 5 && number.allSatisfy(\.isNumber)
    }

    /// Two capitalized words, not in `taken` in any case. A number is added only when every pair
    /// is taken.
    public static func pick(taken: Set<String>, using rng: inout some RandomNumberGenerator) -> String {
        let taken = Set(taken.map { $0.lowercased() })
        // One random start, then a walk: it ends whatever the source says, and costs one draw
        // while most names are free.
        let start = Int.random(in: pairs.indices, using: &rng)
        for step in pairs.indices {
            let name = pairs[(start + step) % pairs.count]
            if !taken.contains(name.lowercased()) { return name }
        }
        var number = 2
        while taken.contains("\(pairs[start])\(number)".lowercased()) { number += 1 }
        return "\(pairs[start])\(number)"
    }
}
