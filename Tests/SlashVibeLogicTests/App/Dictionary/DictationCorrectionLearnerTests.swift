import Foundation
import Testing
@testable import SlashVibeDomain
import SlashVibeInfrastructure

/// Acceptance examples for the word rules: `docs/modules/VoiceInput/dictionary-auto-learn.md`, "Acceptance
/// examples"; the ids match the document, which shows each sample in its own script. Chinese, Japanese and Korean
/// samples are written here as Unicode escapes. Uses the bundled pronunciation and common-word tables and the system
/// name recognizer, as the app does, with no doubles.
@Suite
struct DictationCorrectionLearnerTests {
    static let language: BundledDictationLanguageSource = {
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SlashVibeApp/Resources/Dictionary")
        return BundledDictationLanguageSource.load(
            pinyinTable: resources.appendingPathComponent("hanzi-pinyin.txt"),
            commonWords: resources.appendingPathComponent("english-common-words.txt"))
    }()

    private func learn(_ original: String, _ corrected: String, rejected: [String] = []) -> [String] {
        DictationCorrectionLearner.learnedWords(
            from: DictationCorrection(original: original, corrected: corrected),
            language: Self.language,
            rejectedKeys: Set(rejected.map(UserDictionaryWord.duplicateKey)))
    }

    @Test(arguments: [
        ("A1", "\u{6211}\u{4EEC}\u{7528}\u{8C46}\u{5B9D}\u{6765}\u{505A}\u{8BC6}\u{522B}", "\u{6211}\u{4EEC}\u{7528}\u{8C46}\u{5305}\u{6765}\u{505A}\u{8BC6}\u{522B}", "\u{8C46}\u{5305}"),
        ("A2", "\u{628A}\u{8FD9}\u{4E2A}\u{53D1}\u{5230}\u{98DE}\u{901F}\u{7FA4}\u{91CC}", "\u{628A}\u{8FD9}\u{4E2A}\u{53D1}\u{5230}\u{98DE}\u{4E66}\u{7FA4}\u{91CC}", "\u{98DE}\u{4E66}"),
        ("A3", "\u{6253}\u{5F00}\u{98DE}\u{901F}\u{6587}\u{6863}\u{770B}\u{4E00}\u{4E0B}", "\u{6253}\u{5F00}\u{98DE}\u{4E66}\u{6587}\u{6863}\u{770B}\u{4E00}\u{4E0B}", "\u{98DE}\u{4E66}"),
        ("A4", "\u{8C46}\u{5B9D}\u{4ECA}\u{5929}\u{53C8}\u{66F4}\u{65B0}\u{4E86}", "\u{8C46}\u{5305}\u{4ECA}\u{5929}\u{53C8}\u{66F4}\u{65B0}\u{4E86}", "\u{8C46}\u{5305}"),
        ("A5", "\u{660E}\u{5929}\u{53BB}\u{95EE}\u{4E00}\u{4E0B}\u{8C46}\u{5B9D}", "\u{660E}\u{5929}\u{53BB}\u{95EE}\u{4E00}\u{4E0B}\u{8C46}\u{5305}", "\u{8C46}\u{5305}"),
        ("A6", "\u{4ECA}\u{5929}\u{548C}\u{5F20}\u{4E09}\u{4E30}\u{5F00}\u{4F1A}", "\u{4ECA}\u{5929}\u{548C}\u{5F20}\u{4E09}\u{5CF0}\u{5F00}\u{4F1A}", "\u{5F20}\u{4E09}\u{5CF0}"),
        ("A7", "\u{8BF7}\u{8054}\u{7CFB}\u{9EC4}\u{5FD7}\u{519B}\u{786E}\u{8BA4}", "\u{8BF7}\u{8054}\u{7CFB}\u{9EC4}\u{667A}\u{519B}\u{786E}\u{8BA4}", "\u{9EC4}\u{667A}\u{519B}"),
        ("A8", "\u{8FD9}\u{4E2A}\u{9700}\u{6C42}\u{7ED9}\u{5C0F}\u{738B}\u{505A}", "\u{8FD9}\u{4E2A}\u{9700}\u{6C42}\u{7ED9}\u{5C0F}\u{6C6A}\u{505A}", "\u{5C0F}\u{6C6A}"),
        ("A9", "\u{6211}\u{4EEC}\u{5728}\u{7528}\u{659C}\u{6760}\u{5FAE}\u{6CE2}", "\u{6211}\u{4EEC}\u{5728}\u{7528}\u{659C}\u{6760}\u{5FAE}\u{535A}", "\u{5FAE}\u{535A}"),
        ("B1", "\u{6211}\u{4EEC}\u{7528}\u{6597}\u{5B9D}\u{6765}\u{505A}\u{8BC6}\u{522B}", "\u{6211}\u{4EEC}\u{7528}\u{8C46}\u{5305}\u{6765}\u{505A}\u{8BC6}\u{522B}", "\u{8C46}\u{5305}"),
        ("B2", "\u{8FD9}\u{4E2A}\u{4EA4}\u{7ED9}\u{7ACB}\u{96F7}\u{5904}\u{7406}", "\u{8FD9}\u{4E2A}\u{4EA4}\u{7ED9}\u{674E}\u{857E}\u{5904}\u{7406}", "\u{674E}\u{857E}"),
        ("B3", "\u{6628}\u{5929}\u{8DDF}\u{5B63}\u{5EA6}\u{5BBD}\u{804A}\u{4E86}", "\u{6628}\u{5929}\u{8DDF}\u{5409}\u{591A}\u{5BBD}\u{804A}\u{4E86}", "\u{5409}\u{591A}"),
        ("B4", "\u{8BF7}\u{8054}\u{7CFB}\u{674E}\u{857E}\u{786E}\u{8BA4}", "\u{8BF7}\u{8054}\u{7CFB}\u{674E}\u{96F7}\u{786E}\u{8BA4}", "\u{674E}\u{96F7}"),
        ("B5", "\u{8FD9}\u{4E2A}\u{53D1}\u{5230} fei shu \u{7FA4}", "\u{8FD9}\u{4E2A}\u{53D1}\u{5230}\u{98DE}\u{4E66}\u{7FA4}", "\u{98DE}\u{4E66}"),
    ])
    func learnsTheMisheardChineseWordWithoutItsNeighbours(_ id: String, _ original: String, _ corrected: String, _ expected: String) {
        #expect(learn(original, corrected) == [expected], "\(id)")
    }

    @Test(arguments: [
        ("A11", "\u{8FD9}\u{662F}\u{4E0A}\u{4F4D}\u{673A}\u{7684}\u{8BED}\u{97F3}\u{8F93}\u{4EBA}\u{529F}\u{80FD}", "\u{8FD9}\u{662F}\u{4E0A}\u{4F4D}\u{673A}\u{7684}\u{8BED}\u{97F3}\u{8F93}\u{5165}\u{529F}\u{80FD}"),
        ("A12", "\u{6253}\u{5F00}\u{8BBE}\u{7F6E}\u{9875}\u{9762}", "\u{6253}\u{5F00}\u{8BBE}\u{7F6E}\u{754C}\u{9762}"),
        ("D1", "\u{4ED6}\u{8BF4}\u{7684}\u{5BF9}", "\u{5979}\u{8BF4}\u{7684}\u{5BF9}"),
        ("D2", "\u{5728}\u{5417}", "\u{518D}\u{5417}"),
        ("D3", "\u{8FD9}\u{4E2A}\u{65B9}\u{6848}\u{8FD8}\u{884C}", "\u{8FD9}\u{4E2A}\u{65B9}\u{6848}\u{4E0D}\u{884C}"),
        ("D4", "\u{6211}\u{4EEC}\u{7EA6}\u{5728}\u{4E09}\u{70B9}", "\u{6211}\u{4EEC}\u{7EA6}\u{5728}\u{56DB}\u{70B9}"),
        ("D5", "\u{5E2E}\u{6211}\u{8BA2}\u{4E00}\u{5F20}\u{53BB}\u{4E0A}\u{6D77}\u{7684}\u{673A}\u{7968}", "\u{5E2E}\u{6211}\u{8BA2}\u{4E00}\u{5F20}\u{53BB}\u{6DF1}\u{5733}\u{7684}\u{673A}\u{7968}"),
        ("D6", "\u{8FD9}\u{662F}\u{4E00}\u{4E2A}\u{6D4B}\u{8BD5}", "\u{8FD9}\u{662F}\u{4E00}\u{4E2A}\u{6D4B}\u{9A8C}"),
        ("D7", "\u{4ECA}\u{5929}\u{5929}\u{6C14}\u{5F88}\u{597D}\u{6211}\u{4EEC}\u{53BB}\u{516C}\u{56ED}", "\u{4ECA}\u{5929}\u{5929}\u{6C14}\u{5F88}\u{597D}\u{6211}\u{4EEC}\u{53BB}\u{9890}\u{548C}\u{56ED}"),
        ("D8", "\u{90A3}\u{4E2A}\u{7684}\u{8BDD}\u{6211}\u{4EEC}\u{660E}\u{5929}\u{518D}\u{8BF4}", "\u{6211}\u{4EEC}\u{660E}\u{5929}\u{518D}\u{8BF4}"),
        ("D9", "\u{4ED6}\u{505A}\u{7684}\u{5F88}\u{597D}", "\u{4ED6}\u{505A}\u{5F97}\u{5F88}\u{597D}"),
    ])
    func ignoresChineseEditsThatAreNotMishearings(_ id: String, _ original: String, _ corrected: String) {
        #expect(learn(original, corrected).isEmpty, "\(id)")
    }

    @Test(arguments: [
        ("C1", "\u{6211}\u{5728}\u{7528}\u{514B}\u{52B3}\u{5FB7}\u{5199}\u{4EE3}\u{7801}", "\u{6211}\u{5728}\u{7528}Claude\u{5199}\u{4EE3}\u{7801}", "Claude"),
        ("C2", "\u{6211}\u{5728}\u{7528}\u{514B}\u{52B3}\u{5FB7}\u{5199}\u{4EE3}\u{7801}", "\u{6211}\u{5728}\u{7528} Claude \u{5199}\u{4EE3}\u{7801}", "Claude"),
        ("C3", "\u{8FD9}\u{4E2A}\u{529F}\u{80FD}\u{53EB}\u{659C}\u{6760}\u{5FAE}\u{535A}", "\u{8FD9}\u{4E2A}\u{529F}\u{80FD}\u{53EB}SlashVibe", "SlashVibe"),
        ("C4", "\u{8DDF}\u{8FDB}\u{4E00}\u{4E0B}\u{6DF1}\u{5EA6}\u{6C42}\u{7D22}\u{7684}\u{8FDB}\u{5C55}", "\u{8DDF}\u{8FDB}\u{4E00}\u{4E0B}DeepSeek\u{7684}\u{8FDB}\u{5C55}", "DeepSeek"),
        ("C5", "\u{7528} cloud code \u{6539}\u{4E00}\u{4E0B}", "\u{7528} Claude Code \u{6539}\u{4E00}\u{4E0B}", "Claude Code"),
        ("C6", "\u{8FD9}\u{4E2A}\u{7528} react \u{5199}", "\u{8FD9}\u{4E2A}\u{7528} React \u{5199}", "React"),
        ("C7", "\u{628A} pr \u{5408}\u{8FDB} main", "\u{628A} PR \u{5408}\u{8FDB} main", "PR"),
        ("C8", "\u{4EA7}\u{54C1}\u{53EB}\u{659C}\u{6760} vibe\u{FF0C}\u{4ED6}\u{662F}\u{8BED}\u{97F3}\u{8F93}\u{5165}\u{5DE5}\u{5177}", "\u{4EA7}\u{54C1}\u{53EB} SlashVibe\u{FF0C}\u{5B83}\u{662F}\u{8BED}\u{97F3}\u{8F93}\u{5165}\u{5DE5}\u{5177}", "SlashVibe"),
        ("C9", "\u{628A}\u{5B83}\u{4EA4}\u{7ED9}\u{7801}\u{4E91}\u{5904}\u{7406}", "\u{628A}\u{5B83}\u{4EA4}\u{7ED9} Gitee \u{5904}\u{7406}", "Gitee"),
    ])
    func learnsEnglishTermsTypedOverChinese(_ id: String, _ original: String, _ corrected: String, _ expected: String) {
        #expect(learn(original, corrected) == [expected], "\(id)")
    }

    @Test(arguments: [
        ("F1", "Please send the deck to Shunade by Friday", "Please send the deck to Sinead by Friday", "Sinead"),
        ("F2", "we deploy on vercell", "we deploy on Vercel", "Vercel"),
        ("F3", "ping Katherine about it", "ping Kathryn about it", "Kathryn"),
        ("F4", "talk to Jon tomorrow", "talk to John tomorrow", "John"),
        ("F5", "we use postgress for this", "we use Postgres for this", "Postgres"),
        ("F6", "we deployed to cooper netties", "we deployed to Kubernetes", "Kubernetes"),
        ("F7", "open the lama index docs", "open the LlamaIndex docs", "LlamaIndex"),
        ("F8", "ask chris hemsworth", "ask Chris Hemsworth", "Chris Hemsworth"),
        ("G1", "I use git hub every day", "I use GitHub every day", "GitHub"),
        ("G2", "log into super base", "log into Supabase", "Supabase"),
        ("G3", "rewrite it in type script", "rewrite it in TypeScript", "TypeScript"),
        ("G4", "ask chat gpt", "ask ChatGPT", "ChatGPT"),
        ("G5", "build it with next js", "build it with Next.js", "Next.js"),
        ("G6", "upgrade node js", "upgrade Node.js", "Node.js"),
        ("G7", "use cloud code for it", "use Claude Code for it", "Claude Code"),
        ("G8", "try open whisper tonight", "try OpenWhispr tonight", "OpenWhispr"),
        ("H1", "call the api", "call the API", "API"),
        ("H2", "open a pr", "open a PR", "PR"),
        ("H3", "spin up an ec2 box", "spin up an EC2 box", "EC2"),
        ("H4", "host it on a w s", "host it on AWS", "AWS"),
        ("H5", "I use iphone", "I use iPhone", "iPhone"),
        ("H6", "built with react", "built with React", "React"),
        ("H7", "meet john at noon", "meet John at noon", "John"),
    ])
    func learnsEnglishNamesBrandsAndAcronyms(_ id: String, _ original: String, _ corrected: String, _ expected: String) {
        #expect(learn(original, corrected) == [expected], "\(id)")
    }

    @Test(arguments: [
        ("H8", "please check", "Please check"),
        ("I1", "put it over their", "put it over there"),
        ("I2", "I don't know weather it works", "I don't know whether it works"),
        ("I3", "it will affect the result", "it will effect the result"),
        ("I4", "we accept fridays", "we except fridays"),
        ("I5", "I run it yesterday", "I ran it yesterday"),
        ("I6", "run the test again", "run the tests again"),
        ("I7", "lets go", "let's go"),
        ("I8", "dont do that", "don't do that"),
        ("I9", "pick a color", "pick a colour"),
        ("I10", "can you check this", "could you verify this"),
        ("I11", "there are five items", "there are 5 items"),
        ("I12", "email john at gmail dot com", "email john@gmail.com"),
        ("I13", "why did it break", "what did it break"),
        ("I14", "I think the cat is cute", "I think the dog is cute"),
        ("I15", "the meeting is on monday", "the meeting is on tuesday"),
        ("I16", "the meeting is on Monday", "the meeting is on Tuesday"),
        ("I17", "ok", "OK"),
        ("I18", "we should meet tomorrow morning", "let us cancel everything instead"),
        ("I19", "hello, world", "hello world"),
        ("I20", "add more", "add more text here"),
    ])
    func ignoresOrdinaryEnglishEdits(_ id: String, _ original: String, _ corrected: String) {
        #expect(learn(original, corrected).isEmpty, "\(id)")
    }

    /// Other languages accept only strong proper-name signals: `dictionary-auto-learn.md`, "Other languages".
    @Test(arguments: [
        ("RU3", "открой гитхаб", "открой GitHub", "GitHub"),
        ("AR2", "استخدم جيت هاب", "استخدم GitHub", "GitHub"),
        ("JA4", "\u{30AF}\u{30ED}\u{30FC}\u{30C9}\u{3092}\u{4F7F}\u{3046}", "Claude\u{3092}\u{4F7F}\u{3046}", "Claude"),
        ("KO1", "\u{AE43}\u{D5C8}\u{BE0C}\u{C5D0} \u{C62C}\u{B824}", "GitHub\u{C5D0} \u{C62C}\u{B824}", "GitHub"),
        ("TH2", "ใช้ไลน์ส่ง", "ใช้ LINE ส่ง", "LINE"),
        ("ES6", "abre un pr mañana", "abre un PR mañana", "PR"),
        ("ID4", "pakai toko pedia", "pakai Tokopedia", "Tokopedia"),
        ("FR3", "envoie ça à jean pierre", "envoie ça à Jean-Pierre", "Jean-Pierre"),
    ])
    func learnsOnlyStrongNameSignalsInOtherLanguages(_ id: String, _ original: String, _ corrected: String, _ expected: String) {
        #expect(learn(original, corrected) == [expected], "\(id)")
    }

    @Test(arguments: [
        ("ES2", "la casa es grande", "la cosa es grande"),
        ("ES3", "esta bien", "está bien"),
        ("ES5", "el perro come", "los perros comen"),
        ("FR1", "c'est ces livres", "c'est ses livres"),
        ("FR2", "je parle a Marie", "je parle à Marie"),
        ("PT1", "mas eu quero", "mais eu quero"),
        ("RU1", "кот спит", "кит спит"),
        ("RU2", "встреча с Ивановым", "встреча с Ивановой"),
        ("ID3", "dia sudah pergi", "dia telah pergi"),
        ("AR1", "ذهبت إلى المدرسه", "ذهبت إلى المدرسة"),
        ("AR3", "الولد يلعب", "البنت تلعب"),
        ("BN1", "আমি ভাত খাই", "আমি ভাত খাবো"),
        ("HI1", "मैं घर जा रहा हूं", "मैं घर जा रही हूं"),
        ("JA2", "\u{3053}\u{308C}\u{306F}\u{6A4B}\u{3067}\u{3059}", "\u{3053}\u{308C}\u{306F}\u{7BB8}\u{3067}\u{3059}"),
        ("JA3", "\u{3061}\u{3087}\u{3063}\u{3068}\u{307E}\u{3063}\u{3066}", "\u{3061}\u{3087}\u{3063}\u{3068}\u{5F85}\u{3063}\u{3066}"),
        ("KO2", "\u{B098}\u{B294} \u{D559}\u{AD50}\u{C5D0} \u{AC14}\u{B2E4}", "\u{B098}\u{B294} \u{D559}\u{AD50}\u{C5D0} \u{AC11}\u{B2C8}\u{B2E4}"),
        ("TH1", "ฉันชอบกินข้าว", "ฉันชอบกินขนม"),
        ("VI1", "tôi đi học", "tôi đi làm"),
        ("DE1", "wir treffen herrn müller", "wir treffen Herrn Müller"),
        ("DE2", "das ist gut", "dass ist gut"),
    ])
    func ignoresOrdinaryEditsInOtherLanguages(_ id: String, _ original: String, _ corrected: String) {
        #expect(learn(original, corrected).isEmpty, "\(id)")
    }

    @Test func pairsUpSeveralFixesInOneSentenceUpToTheBatchLimit() {
        #expect(learn("so we use cursor and vercell and super base for the app",
                      "so we use Cursor and Vercel and Supabase for the app") == ["Cursor", "Vercel", "Supabase"])
        let many = learn("Shunade Kubernets Postgress Terraformm and Graphanna are here today with everyone else and more people",
                         "Sinead Kubernetes Postgres Terraform and Grafana are here today with everyone else and more people")
        #expect(many.count == DictationCorrectionLearner.maxWordsPerCorrection)
    }

    /// Several misheard words in one short sentence: `dictionary-auto-learn.md`, "Alignment" and "English".
    @Test(.bug(id: "auto-learn-several-fixes", "Fixing several misheard words in one short sentence learned nothing, a whole phrase, or a contraction"),
          arguments: [
        ("M1", "\u{8C46}\u{5B9D}\u{98DE}\u{901F}\u{514B}\u{52B3}\u{5FB7}\u{3002}", "\u{8C46}\u{5305}\u{98DE}\u{4E66}Claude\u{3002}",
         ["\u{8C46}\u{5305}", "\u{98DE}\u{4E66}", "Claude"]),
        ("M2", "I don't know weather vercell works.", "I don't know whether Vercel works.", ["Vercel"]),
        ("M3", "Their using super base.", "They're using Supabase.", ["Supabase"]),
        ("M4", "We use super base and vercell and next js and type script.",
         "We use Supabase and Vercel and Next.js and TypeScript.", ["Supabase", "Vercel", "Next.js"]),
        ("M5", "Lets move the api to super base.", "Let's move the API to Supabase.", ["API", "Supabase"]),
        ("M6", "ask chat gpt or cloud.", "Ask ChatGPT or Claude.", ["ChatGPT", "Claude"]),
        ("M7", "We should use react not angular.", "We should use React, not Angular.", ["React", "Angular"]),
        ("M8", "Send the deck to shunade by friday.", "Send the deck to Sinead by Friday.", ["Sinead"]),
        ("M9", "I use cursor and cloud code every day.", "I use Cursor and Claude Code every day.", ["Cursor", "Claude Code"]),
    ])
    func learnsEachMisheardWordWhenOneSentenceHasSeveral(_ id: String, _ original: String, _ corrected: String, _ expected: [String]) {
        #expect(learn(original, corrected) == expected, "\(id)")
    }

    /// `dictionary-auto-learn.md`, "Chinese", rule 3.
    @Test(.bug(id: "auto-learn-laude", "Learned laude when only the Han half of a name recognized as C plus two characters was replaced"))
    func doesNotLearnHalfANameWhoseLatinLetterWasLeftUnchanged() {
        #expect(learn("\u{6211}\u{5728}\u{7528} C \u{52B3}\u{5FB7}\u{5199}\u{4EE3}\u{7801}",
                      "\u{6211}\u{5728}\u{7528} C laude \u{5199}\u{4EE3}\u{7801}").isEmpty)
        #expect(learn("\u{6211}\u{5728}\u{7528}C\u{52B3}\u{5FB7}\u{5199}\u{4EE3}\u{7801}",
                      "\u{6211}\u{5728}\u{7528}C laude\u{5199}\u{4EE3}\u{7801}").isEmpty)
        #expect(learn("\u{6211}\u{5728}\u{7528} C \u{52B3}\u{5FB7}\u{5199}\u{4EE3}\u{7801}",
                      "\u{6211}\u{5728}\u{7528} Claude \u{5199}\u{4EE3}\u{7801}") == ["Claude"])
    }

    @Test func skipsWordsTheUserDeletedBefore() {
        #expect(learn("ask Shunade", "ask Sinead", rejected: ["Sinead"]).isEmpty)
    }
}
