import Foundation

/// 内置状态听歌意图类别：当歌曲具有 `mood` 自定义标签时优先按自定义标签的情绪、听感与场景信号判定。
public enum ListeningMoodKind: String, Codable, CaseIterable, Hashable, Sendable {
    case calm
    case focus
    case workout
    case bedtime
}

/// 一首歌的 `mood`（自定义标签）解析出的流派补充位掩码与状态/场景信号。
public struct ListeningMoodClassification: Equatable, Sendable {
    public struct Signals: OptionSet, Equatable, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }

        public static let hasAnyTag = Signals(rawValue: 1 << 0)
        public static let hasMoodOrSceneTag = Signals(rawValue: 1 << 1)
        public static let calm = Signals(rawValue: 1 << 2)
        public static let focus = Signals(rawValue: 1 << 3)
        public static let workout = Signals(rawValue: 1 << 4)
        public static let bedtime = Signals(rawValue: 1 << 5)
        public static let melancholyOrSlow = Signals(rawValue: 1 << 6)
        public static let highEnergy = Signals(rawValue: 1 << 7)
    }

    public static let empty = ListeningMoodClassification(genreMask: 0, signals: [])

    public var genreMask: UInt16
    public var signals: Signals

    public init(genreMask: UInt16 = 0, signals: Signals = []) {
        self.genreMask = genreMask
        self.signals = signals
    }

    /// 返回 `true` 表示自定义标签明确匹配该状态意图（不再要求原始 `genre` 落在启发式流派内）；
    /// 返回 `false` 表示自定义标签明确排斥该状态意图（例如慢速抒情流行歌排斥「运动」）；
    /// 返回 `nil` 表示无相关情绪/场景标签，交回原有流派启发式兜底。
    public func evaluate(_ kind: ListeningMoodKind, effectiveGenreMask: UInt16) -> Bool? {
        guard signals.contains(.hasAnyTag) else { return nil }
        switch kind {
        case .calm:
            if signals.contains(.calm), !signals.contains(.workout) { return true }
            if signals.contains(.workout) || signals.contains(.highEnergy) { return false }
            return nil
        case .focus:
            if signals.contains(.focus), !signals.contains(.workout), !signals.contains(.highEnergy) { return true }
            if signals.contains(.workout) || signals.contains(.highEnergy) { return false }
            return nil
        case .workout:
            if signals.contains(.workout) { return true }
            if signals.contains(.calm) || signals.contains(.bedtime) || signals.contains(.melancholyOrSlow) {
                return false
            }
            if signals.contains(.highEnergy) { return true }
            // 已打过情绪/场景标签（如「浪漫」「思念」「怀旧」「独处」）但没有任何运动或高能量信号：
            // 仅凭「流行」流派不再盲目归入「运动」，而摇滚/电子/说唱若无慢歌反证仍保持匹配。
            if signals.contains(.hasMoodOrSceneTag) {
                let energeticMask = ListeningGenreFamily.mask(of: ListeningGenreFamily.energetic)
                return (effectiveGenreMask & energeticMask) != 0
            }
            return nil
        case .bedtime:
            if signals.contains(.bedtime), !signals.contains(.workout), !signals.contains(.highEnergy) { return true }
            if signals.contains(.calm), !signals.contains(.workout), !signals.contains(.highEnergy) { return true }
            if signals.contains(.workout) || signals.contains(.highEnergy) { return false }
            return nil
        }
    }
}

/// 将 `Song.mood`（分号分隔的自定义标签）映射为流派家族补充掩码与情绪/场景信号。
public enum ListeningMoodClassifier {
    private static let calmTerms: [String] = [
        "\u{5E73}\u{9759}", "\u{5E73}\u{975C}", "\u{8212}\u{7F13}", "\u{8212}\u{7DE9}", "\u{6CBB}\u{6108}", "\u{6CBB}\u{7652}", "\u{5B89}\u{9759}", "\u{5B89}\u{975C}", "\u{653E}\u{677E}", "\u{653E}\u{9B06}",
        "\u{7A7A}\u{7075}", "\u{7A7A}\u{9748}", "\u{6E29}\u{67D4}", "\u{6EAB}\u{67D4}", "\u{9759}\u{8C27}", "\u{975C}\u{8B10}", "\u{5B81}\u{9759}", "\u{5BE7}\u{975C}", "\u{60EC}\u{610F}", "\u{611C}\u{610F}",
    ]
    private static let calmWords: Set<String> = [
        "calm", "peaceful", "soothing", "healing", "relax", "relaxing", "chill", "chillout",
        "gentle", "serene", "tranquil", "mellow", "ambient",
    ]

    private static let focusTerms: [String] = [
        "\u{5B66}\u{4E60}", "\u{5B78}\u{7FD2}", "\u{4E13}\u{6CE8}", "\u{5C08}\u{6CE8}", "\u{5496}\u{5561}\u{5385}", "\u{5496}\u{5561}\u{5EF3}", "\u{5496}\u{5561}\u{9986}", "\u{5496}\u{5561}\u{9928}", "\u{9605}\u{8BFB}", "\u{95B1}\u{8B80}",
        "\u{5DE5}\u{4F5C}", "\u{529E}\u{516C}", "\u{8FA6}\u{516C}", "\u{4E66}\u{623F}", "\u{66F8}\u{623F}", "\u{51A5}\u{60F3}", "\u{8F7B}\u{97F3}\u{4E50}", "\u{8F15}\u{97F3}\u{6A02}", "\u{7EAF}\u{97F3}\u{4E50}", "\u{7D14}\u{97F3}\u{6A02}",
        "\u{5668}\u{4E50}", "\u{5668}\u{6A02}", "\u{94A2}\u{7434}", "\u{92FC}\u{7434}", "\u{5F26}\u{4E50}", "\u{5F26}\u{6A02}",
    ]
    private static let focusWords: Set<String> = [
        "focus", "study", "studying", "reading", "cafe", "coffee", "work", "concentration",
        "meditation", "instrumental", "piano", "strings", "lofi",
    ]

    private static let workoutTerms: [String] = [
        "\u{8FD0}\u{52A8}", "\u{904B}\u{52D5}", "\u{5065}\u{8EAB}", "\u{8DD1}\u{6B65}", "\u{591C}\u{8DD1}", "\u{52A8}\u{611F}", "\u{52D5}\u{611F}", "\u{6FC0}\u{6602}", "\u{6D3E}\u{5BF9}", "\u{6D3E}\u{5C0D}",
        "\u{8E66}\u{8FEA}", "\u{52B2}\u{7206}", "\u{52C1}\u{7206}", "\u{71C3}", "\u{9F13}\u{70B9}", "\u{9F13}\u{9EDE}", "\u{5FEB}\u{8282}\u{594F}", "\u{5FEB}\u{7BC0}\u{594F}",
    ]
    private static let workoutWords: Set<String> = [
        "workout", "fitness", "gym", "running", "cardio", "training", "sport", "sports",
        "upbeat", "energetic", "party", "hype", "drivingbeat",
    ]

    private static let bedtimeTerms: [String] = [
        "\u{7761}\u{7720}", "\u{7761}\u{524D}", "\u{52A9}\u{7720}", "\u{5B89}\u{7720}", "\u{5165}\u{7761}", "\u{665A}\u{5B89}", "\u{6447}\u{7BEE}\u{66F2}", "\u{6416}\u{7C43}\u{66F2}", "\u{6DF1}\u{591C}",
    ]
    private static let bedtimeWords: Set<String> = [
        "sleep", "sleeping", "bedtime", "lullaby", "goodnight", "nighttime",
    ]

    private static let melancholyOrSlowTerms: [String] = [
        "\u{60B2}\u{4F24}", "\u{60B2}\u{50B7}", "\u{5FE7}\u{90C1}", "\u{6182}\u{9B31}", "\u{4F24}\u{611F}", "\u{50B7}\u{611F}", "\u{5B64}\u{72EC}", "\u{5B64}\u{7368}", "\u{601D}\u{5FF5}", "\u{82E6}\u{60C5}",
        "\u{50AC}\u{6CEA}", "\u{50AC}\u{6DDA}", "\u{6162}\u{6B4C}", "\u{6162}\u{901F}", "\u{6292}\u{60C5}", "\u{5FC3}\u{788E}", "\u{9057}\u{61BE}", "\u{907A}\u{61BE}", "\u{72EC}\u{5904}", "\u{7368}\u{8655}",
    ]
    private static let melancholyOrSlowWords: Set<String> = [
        "sad", "melancholy", "melancholic", "lonely", "loneliness", "missing", "ballad",
        "slow", "heartbreak", "nostalgic", "solitude",
    ]

    private static let highEnergyTerms: [String] = [
        "\u{6FC0}\u{6602}", "\u{52A8}\u{611F}", "\u{52D5}\u{611F}", "\u{60C5}\u{611F}\u{7206}\u{53D1}", "\u{60C5}\u{611F}\u{7206}\u{767C}", "\u{7206}\u{53D1}", "\u{7206}\u{767C}", "\u{6D3E}\u{5BF9}", "\u{6D3E}\u{5C0D}",
        "\u{8FD0}\u{52A8}", "\u{904B}\u{52D5}", "\u{5065}\u{8EAB}", "\u{8E66}\u{8FEA}", "\u{8E81}\u{52A8}", "\u{8E81}\u{52D5}", "\u{72C2}\u{6B22}", "\u{72C2}\u{6B61}",
    ]
    private static let highEnergyWords: Set<String> = [
        "energetic", "explosive", "intense", "anthem", "party", "rave", "workout", "fitness",
    ]

    private static let neutralMoodOrSceneTerms: [String] = [
        "\u{6D6A}\u{6F2B}", "\u{5FEB}\u{4E50}", "\u{5FEB}\u{6A02}", "\u{52B1}\u{5FD7}", "\u{52F5}\u{5FD7}", "\u{4E2D}\u{901F}", "\u{9A7E}\u{8F66}", "\u{99D5}\u{8ECA}", "\u{65C5}\u{884C}", "\u{5A5A}\u{793C}", "\u{5A5A}\u{79AE}", "\u{6000}\u{65E7}", "\u{61F7}\u{820A}",
    ]
    private static let neutralMoodOrSceneWords: Set<String> = [
        "romantic", "happy", "joyful", "inspiring", "midtempo", "driving", "roadtrip", "travel", "wedding", "nostalgia",
    ]

    /// 自定义标签里的纯语言词（如「粤语」「国语」）不应单独把古典/爵士/原声带污染成「流行」。
    private static let pureLanguageFoldedTokens: Set<String> = [
        "\u{7CA4}\u{8BED}", "\u{7CB5}\u{8A9E}", "\u{56FD}\u{8BED}", "\u{570B}\u{8A9E}", "\u{666E}\u{901A}\u{8BDD}", "\u{666E}\u{901A}\u{8A71}", "\u{534E}\u{8BED}", "\u{83EF}\u{8A9E}", "\u{82F1}\u{8BED}", "\u{82F1}\u{8A9E}",
        "\u{65E5}\u{8BED}", "\u{65E5}\u{8A9E}", "\u{97E9}\u{8BED}", "\u{97D3}\u{8A9E}", "\u{95FD}\u{5357}\u{8BED}", "\u{95A9}\u{5357}\u{8A9E}", "\u{6CD5}\u{8BED}", "\u{6CD5}\u{8A9E}", "\u{5FB7}\u{8BED}", "\u{5FB7}\u{8A9E}",
        "\u{897F}\u{73ED}\u{7259}\u{8BED}", "\u{897F}\u{73ED}\u{7259}\u{8A9E}", "\u{4FC4}\u{8BED}", "\u{4FC4}\u{8A9E}",
    ]

    public static func classification(for mood: String?) -> ListeningMoodClassification {
        let tags = GenreTagValues.names(in: mood)
        guard !tags.isEmpty else { return .empty }
        var combined = ListeningMoodClassification(genreMask: 0, signals: [.hasAnyTag])
        for tag in tags {
            let single = classifySingleTag(tag)
            combined.genreMask |= single.genreMask
            combined.signals.formUnion(single.signals)
        }
        return combined
    }

    fileprivate static func classifySingleTag(_ rawTag: String) -> ListeningMoodClassification {
        let folded = ListeningTextKey.folded(rawTag)
        guard !folded.isEmpty else { return .empty }
        let words = Set(
            folded
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
        )

        var genreMask: UInt16 = 0
        if !pureLanguageFoldedTokens.contains(folded) {
            var families = ListeningGenreClassifier.families(for: rawTag)
            if folded == "r&b" || folded == "rnb" || words.contains("rnb") {
                families.insert(.pop)
            }
            if folded.contains("\u{4E2D}\u{56FD}\u{98CE}") || folded.contains("\u{4E2D}\u{570B}\u{98A8}") || folded.contains("\u{53E4}\u{98CE}") || folded.contains("\u{53E4}\u{98A8}") {
                families.insert(.pop)
            }
            if folded.contains("\u{5F26}\u{4E50}") || folded.contains("\u{5F26}\u{6A02}") {
                families.insert(.classical)
            }
            if folded.contains("\u{7535}\u{89C6}") || folded.contains("\u{96FB}\u{8996}") {
                families.insert(.soundtrack)
            }
            genreMask = ListeningGenreFamily.mask(of: families)
        }

        var signals: ListeningMoodClassification.Signals = [.hasAnyTag]
        if matches(folded: folded, words: words, cjk: calmTerms, latin: calmWords) {
            signals.formUnion([.calm, .hasMoodOrSceneTag])
        }
        if matches(folded: folded, words: words, cjk: focusTerms, latin: focusWords) {
            signals.formUnion([.focus, .hasMoodOrSceneTag])
        }
        if matches(folded: folded, words: words, cjk: workoutTerms, latin: workoutWords) {
            signals.formUnion([.workout, .hasMoodOrSceneTag])
        }
        if matches(folded: folded, words: words, cjk: bedtimeTerms, latin: bedtimeWords) {
            signals.formUnion([.bedtime, .hasMoodOrSceneTag])
        }
        if matches(folded: folded, words: words, cjk: melancholyOrSlowTerms, latin: melancholyOrSlowWords) {
            signals.formUnion([.melancholyOrSlow, .hasMoodOrSceneTag])
        }
        if matches(folded: folded, words: words, cjk: highEnergyTerms, latin: highEnergyWords) {
            signals.formUnion([.highEnergy, .hasMoodOrSceneTag])
        }
        if matches(folded: folded, words: words, cjk: neutralMoodOrSceneTerms, latin: neutralMoodOrSceneWords) {
            signals.insert(.hasMoodOrSceneTag)
        }
        return ListeningMoodClassification(genreMask: genreMask, signals: signals)
    }

    private static func matches(
        folded: String,
        words: Set<String>,
        cjk: [String],
        latin: Set<String>
    ) -> Bool {
        if !words.isDisjoint(with: latin) { return true }
        return cjk.contains { folded.contains($0) }
    }

    /// 整库遍历（40 万首级）按单个标签词缓存分类结果，字典规模受独立标签词数约束（通常几百项），
    /// 避免组合字符串爆炸，未打标曲目零分配立即返回。
    public struct Memo {
        private static let maxWholeCacheEntries = 4_096
        private static let maxTokenCacheEntries = 4_096
        private var wholeCache: [String: ListeningMoodClassification] = [:]
        private var tokenCache: [String: ListeningMoodClassification] = [:]

        public init() {}

        public mutating func classification(for mood: String?) -> ListeningMoodClassification {
            guard let mood, !mood.isEmpty else { return .empty }
            if let cached = wholeCache[mood] { return cached }
            let tags = GenreTagValues.names(in: mood)
            guard !tags.isEmpty else {
                if wholeCache.count < Self.maxWholeCacheEntries {
                    wholeCache[mood] = .empty
                }
                return .empty
            }
            var combined = ListeningMoodClassification(genreMask: 0, signals: [.hasAnyTag])
            for tag in tags {
                let single: ListeningMoodClassification
                if let hit = tokenCache[tag] {
                    single = hit
                } else {
                    let computed = ListeningMoodClassifier.classifySingleTag(tag)
                    if tokenCache.count < Self.maxTokenCacheEntries {
                        tokenCache[tag] = computed
                    }
                    single = computed
                }
                combined.genreMask |= single.genreMask
                combined.signals.formUnion(single.signals)
            }
            if wholeCache.count < Self.maxWholeCacheEntries {
                wholeCache[mood] = combined
            }
            return combined
        }
    }
}

/// Small deterministic generator (SplitMix64) for "stable within a day"
/// choices. Not for anything security related.
public struct ListeningSeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A stable 64-bit seed from text (FNV-1a), e.g. an album ID plus a day.
    public static func seed(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    /// A value in 0..<1 that depends only on `text`.
    public static func unitNoise(_ text: String) -> Double {
        var generator = ListeningSeededGenerator(seed: seed(text))
        return Double(generator.next() >> 11) / Double(1 << 53)
    }
}

/// CJK genre words, matched anywhere in a folded genre tag. Data matched
/// against tags written by taggers and servers, never shown as UI copy.
enum ListeningGenreTerms {
    static let pop: [String] = ["\u{6D41}\u{884C}", "\u{56FD}\u{8BED}", "\u{570B}\u{8A9E}", "\u{7CA4}\u{8BED}", "\u{7CB5}\u{8A9E}", "\u{534E}\u{8BED}", "\u{83EF}\u{8A9E}", "\u{6E2F}\u{53F0}", "ポップ", "\u{6B4C}\u{8C23}", "\u{6B4C}\u{8B20}"]
    static let rock: [String] = ["\u{6447}\u{6EDA}", "\u{6416}\u{6EFE}", "\u{91D1}\u{5C5E}", "\u{91D1}\u{5C6C}", "\u{670B}\u{514B}", "ロック"]
    static let electronic: [String] = ["\u{7535}\u{5B50}", "\u{96FB}\u{5B50}", "\u{821E}\u{66F2}", "エレクトロ", "テクノ"]
    static let classical: [String] = ["\u{53E4}\u{5178}", "\u{4EA4}\u{54CD}", "\u{4EA4}\u{97FF}", "\u{6B4C}\u{5267}", "\u{6B4C}\u{5287}", "\u{5BA4}\u{5185}\u{4E50}", "\u{5BA4}\u{5167}\u{6A02}", "クラシック"]
    static let jazz: [String] = ["\u{7235}\u{58EB}", "\u{84DD}\u{8C03}", "\u{85CD}\u{8ABF}", "ジャズ", "ブルース"]
    static let soundtrack: [String] = ["\u{539F}\u{58F0}", "\u{539F}\u{8072}", "\u{5F71}\u{89C6}", "\u{5F71}\u{8996}", "\u{7535}\u{5F71}", "\u{96FB}\u{5F71}", "\u{52A8}\u{6F2B}", "\u{52D5}\u{6F2B}", "\u{52A8}\u{753B}", "\u{52D5}\u{756B}", "\u{6E38}\u{620F}", "\u{904A}\u{6232}", "\u{914D}\u{4E50}", "\u{914D}\u{6A02}", "サウンドトラック", "アニメ"]
    static let folk: [String] = ["\u{6C11}\u{8C23}", "\u{6C11}\u{8B20}", "\u{4E61}\u{6751}", "\u{9109}\u{6751}", "\u{6C11}\u{6B4C}", "フォーク"]
    static let hipHop: [String] = ["\u{8BF4}\u{5531}", "\u{8AAA}\u{5531}", "\u{563B}\u{54C8}", "\u{9976}\u{820C}", "\u{9952}\u{820C}", "ヒップホップ"]
    static let easyListening: [String] = ["\u{8F7B}\u{97F3}\u{4E50}", "\u{8F15}\u{97F3}\u{6A02}", "\u{7EAF}\u{97F3}\u{4E50}", "\u{7D14}\u{97F3}\u{6A02}", "\u{65B0}\u{4E16}\u{7EAA}", "\u{65B0}\u{4E16}\u{7D00}", "\u{5668}\u{4E50}", "\u{5668}\u{6A02}", "\u{94A2}\u{7434}", "\u{92FC}\u{7434}", "\u{51A5}\u{60F3}", "\u{653E}\u{677E}", "\u{653E}\u{9B06}", "ヒーリング"]
}
