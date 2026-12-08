import Foundation
import QwenVoiceCore
import VocelloDesktopCore

/// `vocello history`: the Mac app's History, read-only (RF-26). Every read is
/// one short read-only transaction on the app's store; nothing here migrates,
/// reconciles or writes it.
public enum HistoryCommand {
    struct Shown: Encodable, Sendable {
        let item: DesktopHistoryItem
        let completionReceipt: GenerationCompletionReceipt?
    }

    struct Exported: Encodable, Sendable {
        let id: String
        let destination: String
        let outcome: DesktopHistoryExport.Outcome
        let bytes: Int64
    }

    @MainActor
    public static func run(action: String, _ args: Args) async throws {
        let reader = DesktopHistoryReader(root: CLIPaths.dataDirectory(override: args.string("data-dir")))
        do {
            switch action {
            case "list", "search":
                try list(reader, args, query: action == "search" ? args.positionals.first ?? "" : "")
            case "show":
                try show(reader, id: try itemID(args))
            case "export":
                try export(reader, id: try itemID(args), args)
            default:
                throw CLIError(.internalError, "no handler for history \(action)")
            }
        } catch let error as DesktopHistoryError {
            throw cliError(for: error)
        }
    }

    /// A History read refusal as the contract reports it.
    static func cliError(for error: DesktopHistoryError) -> CLIError {
        switch error {
        case .schemaNewer:
            CLIError(.historySchemaNewer, error.errorDescription ?? "", hint: "update the CLI to the app's version")
        case .schemaOlder:
            CLIError(.configError, error.errorDescription ?? "", hint: "open Vocello once, then retry")
        case .busy:
            CLIError(.storeBusy, error.errorDescription ?? "", hint: "the app is writing History; retry")
        case .appRunning:
            CLIError(
                .storeBusy, error.errorDescription ?? "",
                hint: "quit Vocello and retry; a shared History lock (RF-30) will lift this"
            )
        case .damaged:
            CLIError(.ioError, error.errorDescription ?? "", hint: "open Vocello, which recovers History")
        }
    }

    static func itemID(_ args: Args) throws -> Int64 {
        let raw = args.positionals.first ?? ""
        guard let id = Int64(raw), id > 0 else {
            throw CLIError(.invalidInput, "invalid History id '\(raw)'", hint: "ids are the `id` values `vocello history list` prints")
        }
        return id
    }

    static func limit(_ args: Args) throws -> Int {
        guard let raw = args.string("limit") else { return 50 }
        guard let value = Int(raw), (1 ... 500).contains(value) else {
            throw CLIError(.invalidInput, "invalid --limit '\(raw)' (use 1 to 500)")
        }
        return value
    }

    static func list(_ reader: DesktopHistoryReader, _ args: Args, query: String) throws {
        let order = try args.string("order").map { raw -> DesktopHistoryOrder in
            guard let order = DesktopHistoryOrder(rawValue: raw.lowercased()) else {
                throw CLIError(.invalidInput, "invalid --order '\(raw)' (use \(DesktopHistoryOrder.allCases.map(\.rawValue).joined(separator: " | ")))")
            }
            return order
        } ?? .newest
        let mode = try args.string("mode").map { try GenerateCommand.parseModeString($0).rawValue }
        let page = try reader.page(mode: mode, query: query, order: order, limit: try limit(args))
        if page.longFormRecoveryPending {
            CLIPresenter.warn(
                "long_form_recovery_pending",
                "a long-form project awaits recovery in the app; project rows are withheld until it reconciles"
            )
        }
        if CLIPresenter.isMachine {
            CLIPresenter.succeed(page)
            return
        }
        guard !page.items.isEmpty else {
            print(reader.exists ? "(no matching History)" : "(no History yet)")
            return
        }
        let localTime = DateFormatter()
        localTime.dateFormat = "yyyy-MM-dd HH:mm"
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for item in page.items {
            let when = parser.date(from: item.createdAt).map(localTime.string(from:)) ?? item.createdAt
            let duration = item.durationSeconds.map { unsafe String(format: "%.1fs", $0) } ?? "-"
            let indent = item.longFormRole == "segment" ? "  " : ""
            let preview = item.text.count > 60 ? String(item.text.prefix(60)) + "…" : item.text
            let missing = item.audioExists ? "" : "  (audio missing)"
            let receipt = item.completionReceiptUnreadable == true ? "  (receipt unreadable)" : ""
            print("\(indent)\(item.id)\t\(when)\t\(item.mode)\t\(duration)\t\(preview)\(missing)\(receipt)")
        }
        if page.hasMore {
            note("more rows: raise --limit (at most 500) or narrow with --mode or a search")
        }
    }

    static func show(_ reader: DesktopHistoryReader, id: Int64) throws {
        guard let detail = try reader.detail(id: id) else {
            throw CLIError(.historyItemNotFound, "no History item \(id)", hint: "see `vocello history list`")
        }
        if CLIPresenter.isMachine {
            CLIPresenter.succeed(Shown(item: detail.item, completionReceipt: detail.completionReceipt))
            return
        }
        let item = detail.item
        print("\(item.id)\t\(item.createdAt)\t\(item.mode)")
        if let voice = item.voice { print("voice: \(voice)") }
        if let delivery = item.delivery { print("delivery: \(delivery)") }
        if let seed = item.seed { print("seed: \(seed)") }
        if let role = item.longFormRole { print("long-form: \(role) of \(item.longFormProjectID ?? "?")") }
        print("audio: \(item.audioPath)\(item.audioExists ? "" : " (missing)")")
        if item.completionReceiptUnreadable == true { print("receipt: unreadable by this build") }
        print("text: \(item.text)")
    }

    static func export(_ reader: DesktopHistoryReader, id: Int64, _ args: Args) throws {
        guard let detail = try reader.detail(id: id) else {
            throw CLIError(.historyItemNotFound, "no History item \(id)", hint: "see `vocello history list`")
        }
        let source = URL(fileURLWithPath: detail.item.audioPath)
        guard detail.item.audioExists else {
            throw CLIError(.inputFileNotFound, "History item \(id)'s audio file is gone")
        }
        let out = try args.require("out", "a .wav file path to copy the take to")
        let destination = URL(fileURLWithPath: (out as NSString).expandingTildeInPath).standardizedFileURL
        let replace = args.flag("replace")
        let outcome: DesktopHistoryExport.Outcome
        do {
            try DesktopHistoryExport.check(
                destination: destination, source: source, replace: replace, isTakeAudio: reader.isTakeAudio
            )
            outcome = try DesktopHistoryExport.copy(from: source, to: destination, replace: replace)
        } catch let refusal as DesktopHistoryExport.Refusal {
            switch refusal {
            case .notWAV:
                throw CLIError(.invalidInput, "--out must name a .wav file (got \(out))")
            case .missingFolder:
                throw CLIError(.outputUnavailable, "the folder \(destination.deletingLastPathComponent().path) does not exist")
            case .isFolder:
                throw CLIError(.outputUnavailable, "\(destination.path) is a folder; pass a .wav file path inside it")
            case .exists:
                throw CLIError(.outputUnavailable, "\(destination.path) exists", hint: "pass --replace to overwrite it")
            case .anotherTake:
                throw CLIError(.outputUnavailable, "\(destination.path) is another take in History and is never overwritten")
            }
        }
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber)?.int64Value ?? 0
        if CLIPresenter.isMachine {
            CLIPresenter.succeed(Exported(id: String(id), destination: destination.path, outcome: outcome, bytes: bytes))
        } else {
            print(destination.path)
        }
    }
}

/// `vocello settings`: the Mac app's settings (RF-26), changed as its
/// Settings change them (RF-28).
public enum SettingsCommand {
    struct Rows: Encodable, Sendable {
        let domain: String
        let settings: [DesktopAppSettings.Entry]
    }

    struct One: Encodable, Sendable {
        let setting: DesktopAppSettings.Entry
    }

    /// Sets `name` and tells a running app; the new entry.
    static func set(_ name: String, to value: String, in settings: DesktopAppSettings = DesktopAppSettings()) throws
        -> DesktopAppSettings.Entry {
        let entry: DesktopAppSettings.Entry
        do {
            entry = try settings.set(name, to: value)
        } catch let error as DesktopAppSettings.SetError {
            switch error {
            case .unknownSetting(let name):
                throw CLIError(
                    .invalidInput, "unknown setting '\(name)'",
                    hint: "one of: \(DesktopAppSettings.names.joined(separator: ", "))"
                )
            case .notSettable(let name):
                throw CLIError(.invalidInput, "\(name) is not settable from the CLI", hint: "change it in the Vocello app")
            case .invalidValue(let name, let value, let accepted):
                throw CLIError(.invalidInput, "invalid value '\(value)' for \(name)", hint: "use \(accepted)")
            case .writeFailed(let name):
                throw CLIError(.ioError, "could not store \(name) in the app's preferences (\(settings.domain))")
            }
        }
        if name == "variation" {
            // Nothing was stored, so the app is not told. A value other than Expressive warns, as
            // `--variation` does.
            let requested = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if requested != entry.value {
                CLIPresenter.warn(
                    "variation_retired",
                    "the variation setting is retired: every take samples as expressive",
                    detail: ["requested": .string(requested), "sampled": .string(entry.value)]
                )
            }
            return entry
        }
        DesktopChangeNotice.settings.post()
        return entry
    }

    static func report(_ entry: DesktopAppSettings.Entry) {
        if CLIPresenter.isMachine {
            CLIPresenter.succeed(One(setting: entry))
        } else {
            print("\(entry.name)\t\(entry.value)")
        }
    }

    @MainActor
    public static func run(action: String, _ args: Args) async throws {
        let settings = DesktopAppSettings()
        switch action {
        case "set":
            let name = args.positionals.first ?? ""
            let value = args.positionals.dropFirst().first ?? ""
            report(try set(name, to: value, in: settings))
        case "get":
            let name = args.positionals.first ?? ""
            guard let entry = settings.entry(name) else {
                throw CLIError(
                    .invalidInput, "unknown setting '\(name)'",
                    hint: "one of: \(DesktopAppSettings.names.joined(separator: ", "))"
                )
            }
            if CLIPresenter.isMachine {
                CLIPresenter.succeed(One(setting: entry))
            } else {
                print(entry.value)
            }
        default:
            let entries = settings.all()
            if CLIPresenter.isMachine {
                CLIPresenter.succeed(Rows(domain: settings.domain, settings: entries))
                return
            }
            for entry in entries {
                print("\(entry.name)\t\(entry.value)\(entry.isDefault ? "  (default)" : "")")
            }
        }
    }
}

/// `vocello briefs`: Voice Design's starting briefs, by position (RF-26).
public enum BriefsCommand {
    struct Rows: Encodable, Sendable {
        let language: String
        let descriptionLimit: Int
        let briefs: [DesktopBriefCatalog.Brief]
    }

    @MainActor
    public static func run(_ args: Args) async throws {
        let language = try GenerateCommand.parseLanguage(args) ?? .english
        let briefs = DesktopBriefCatalog.briefs(in: language)
        if CLIPresenter.isMachine {
            CLIPresenter.succeed(Rows(
                language: language.rawValue, descriptionLimit: DesktopBriefCatalog.descriptionLimit, briefs: briefs
            ))
            return
        }
        for brief in briefs { print("\(brief.index)\t\(brief.text)") }
        note("pass one as --voice-brief \"…\" (at most \(DesktopBriefCatalog.descriptionLimit) characters)")
    }
}
