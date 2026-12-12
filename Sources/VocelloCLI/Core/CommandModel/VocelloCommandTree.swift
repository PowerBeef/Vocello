import Foundation

/// The `vocello` command tree: the one declaration the parser, help, shell
/// completions, `capabilities` and `config/cli-contract/v1/commands.json` derive from.
public enum VocelloCommandTree {
    static let modes = ["custom", "design", "clone"]
    static let variants = ["speed", "quality"]
    /// The spellings `--variation` still accepts. Every take samples as
    /// Expressive since RF-58; the other two only add a `variation_retired` warning.
    static let variations = ["expressive", "balanced", "consistent"]

    static let consent = CLIOptionSpec.flag(
        "confirm-consent",
        "confirms you own or have permission to clone this voice (required to clone or save one; ignored otherwise)"
    )

    /// How a saved voice's transcript and quality warnings are decided (enroll, replace, save-take).
    static let enrollmentOptions: [CLIOptionSpec] = [
        .value("transcript", .text, "text", "the clip's words"),
        .flag("audio-only", "save no transcript: the voice conditions on the audio alone"),
        .value("transcribe", .choice(["auto", "always", "never"]), "when",
               "recognize the clip on this Mac without a transcript: auto (default, only if Speech is allowed) | always | never"),
        .value("language", .text, "language", "the reference's language (default: detected from the transcript)"),
        .value("on-warnings", .choice(["keep", "discard", "fail"]), "policy",
               "a reference with quality warnings: keep it | discard it | fail (default)"),
    ]

    /// What a product command does when another engine already runs on this Mac.
    static let engineOptions: [CLIOptionSpec] = [
        .flag("allow-concurrent-engine", "run beside another Vocello engine (an 8 GB Mac refuses a second one without it)"),
        .flag("wait-for-engine", "wait for another Vocello engine on this Mac to exit instead of refusing"),
    ]

    /// The voice and delivery options `generate` and `batch` share.
    static let voiceOptions: [CLIOptionSpec] = [
        .value("mode", .choice(modes), "mode", "custom (default) | design | clone"),
        .value("variant", .choice(variants), "variant", "speed | quality (default: the package the app uses for the mode)"),
        .value("speaker", .text, "id", "(custom) Built-in Voice speaker id; default the contract's (see `vocello speakers list`)"),
        .value("voice-brief", .text, "text", "(design) the voice description"),
        .value("voice", .text, "name|id", "(clone) a saved voice"),
        .value("reference", .file, "wav", "(clone) a reference clip instead of a saved voice"),
        .value("transcript", .text, "text", "(clone) the reference clip's words; with --voice, replaces the saved transcript"),
        consent,
        .value("delivery", .text, "text", "delivery instruction (custom and design; refused in clone)"),
        .value("delivery-cell", .text, "preset.intensity", "(custom) a preset cell such as calm.normal (see `vocello deliveries`)"),
        .flag("app-delivery", "with no delivery given, send the apps' default (Neutral) delivery, as a new Studio draft does"),
        .value("seed", .unsignedInteger, "n", "deterministic sampling seed: the same request and seed reproduce the take"),
        .value("variation", .choice(variations), "variation", "retired: every take samples as expressive (balanced and consistent warn)"),
    ]

    static let generate = CLICommandSpec(
        name: "generate",
        aliases: ["gen"],
        summary: "Synthesize one clip",
        usage: [
            "vocello generate --mode custom|design|clone (--text \"…\" | --text-file <path> | --text -) [options]",
            "vocello custom|design|clone [options]",
        ],
        discussion: """
        Prints the WAV path (text) or the take's result (--json). Without --mode at a terminal, \
        a picker asks for one; elsewhere the mode is custom. A script longer than one take runs as \
        a long-form project, as the apps route it: planned into segments, each a streaming take, \
        joined into the one output. Exits 75 when the engine stopped the take under memory \
        pressure, 130 on Ctrl-C.
        """,
        options: [
            .value("text", .text, "text", "the script (\"-\" reads stdin)"),
            .value("text-file", .file, "path", "read the script from a file (\"-\" reads stdin)"),
        ] + voiceOptions + [
            .value("language", .text, "language",
                   "auto, a Qwen3 language name or a code such as en, fr or ja-JP; omitted is Auto"),
            .value("out", .file, "wav", "write the take to this .wav file (replaced only by a successful take)"),
            .value("long-form", .choice(["auto", "always", "never"]), "when",
                   "run the script as a long-form project: auto (default, past one take, as the apps route it) | always | never"),
            .flag("line-by-line", "one take per line, as the Mac app's line batch runs them (one batch seed, one script language)"),
            .value("out-dir", .directory, "folder", "with --line-by-line: the folder for the takes (default <data>/outputs/cli)"),
            .flag("stream", "streaming synthesis at the app's cadence (the default)"),
            .flag("no-stream", "accumulate the whole take before decoding"),
            .flag("play", "play the take when done"),
            .flag("plan", "resolve the take (model, variant, language, output) and report it without loading a model"),
            .value("client-request-id", .text, "id",
                   "idempotency: a repeated id with the same request replays its result instead of running again"),
        ] + engineOptions
    )

    static let run = CLICommandSpec(
        name: "run",
        summary: "Run JSON generation requests on one warm engine (for agents)",
        usage: [
            "vocello run --request <file|-> [--json|--ndjson]",
            "vocello run --requests <file|-> [--json|--ndjson]",
        ],
        discussion: """
        A request is a JSON object of generate's options (config/cli-contract/v1/generate-request.schema.json), \
        with an optional clientRequestID for idempotency. --requests reads JSONL, one request per line, and runs \
        each on the same engine; a failed request does not stop the others, and the result lists every one.
        """,
        options: [
            .value("request", .file, "path|-", "one request object (- reads stdin)"),
            .value("requests", .file, "path|-", "JSONL: one request per line (- reads stdin)"),
        ] + engineOptions
    )

    static let batch = CLICommandSpec(
        name: "batch",
        summary: "Synthesize many clips with one model load",
        usage: ["vocello batch --file <path|-> --mode custom|design|clone [options]"],
        discussion: """
        One non-empty line per clip; every clip shares the voice, mode and variant. A partial \
        batch keeps its finished outputs, reports every planned row and exits nonzero.
        """,
        options: [
            .value("file", .file, "path", "input lines, one clip per line (\"-\" reads stdin)"),
        ] + voiceOptions + [
            .value("out-dir", .directory, "dir", "output folder (default <data>/outputs/cli/batch)"),
            .flag("long-form", "each line is one long-form project: planned into segments and joined"),
            .flag("capture-codec-trace", "internal diagnostics: keep each take's codec trace", hidden: true),
            .flag("play", "play each result when done"),
        ] + engineOptions,
        refusedOptions: [
            "language": "--language is not supported by batch; use generate or omit it. Batch uses per-text Auto language and non-streaming output.",
            "stream": "--stream is not supported by batch; use generate or omit it. Batch uses per-text Auto language and non-streaming output.",
            "out": "--out is not supported by batch; use generate or omit it. Batch uses per-text Auto language and non-streaming output.",
        ]
    )

    static let voices = CLICommandSpec(
        name: "voices",
        aliases: ["voice"],
        summary: "Manage saved clone voices",
        subcommands: [
            CLICommandSpec(name: "list", aliases: ["ls"], summary: "List saved voices", options: [consent]),
            CLICommandSpec(
                name: "show", summary: "Show one saved voice: its reference, transcript and enrollment record",
                positionals: [CLIPositionalSpec("voice", "the saved voice's name or id", required: true)]
            ),
            CLICommandSpec(
                name: "enroll", aliases: ["add"], summary: "Save a clone voice from a reference clip, as the app does",
                usage: ["vocello voices enroll --name <name> --audio <wav> [--transcript \"…\" | --audio-only] --confirm-consent"],
                discussion: """
                Without --transcript or --audio-only the clip is recognized on this Mac when Speech is already \
                allowed (--transcribe auto, never prompts). A transcript needs its language: detected, or --language. \
                A reference with quality warnings is refused unless --on-warnings keep (a hard-blocking one always is).
                """,
                options: [
                    .value("name", .text, "name", "the voice's name"),
                    .value("audio", .file, "wav", "the reference clip"),
                ] + enrollmentOptions + [consent]
            ),
            CLICommandSpec(
                name: "replace", summary: "Give a saved voice a new reference clip",
                options: [
                    .value("audio", .file, "wav", "the new reference clip"),
                    .value("name", .text, "name", "a new name (default: the voice's own)"),
                ] + enrollmentOptions + [consent],
                positionals: [CLIPositionalSpec("id", "the saved voice id (see `vocello voices list`)", required: true)]
            ),
            CLICommandSpec(
                name: "save-take", summary: "Save a Design or Clone take from History as a voice",
                options: [
                    .value("name", .text, "name", "the voice's name (default: as the app suggests it)"),
                ] + enrollmentOptions + [consent],
                positionals: [CLIPositionalSpec("id", "the History id (see `vocello history list`)", required: true)]
            ),
            CLICommandSpec(
                name: "banks", summary: "List saved voices grouped into Clone delivery banks (<Name> and <Name> (<Preset>))"
            ),
            CLICommandSpec(
                name: "delete", aliases: ["rm"], summary: "Delete a saved voice",
                options: [.value("id", .text, "id", "the saved voice id (see `vocello voices list`)"), consent]
            ),
        ],
        defaultSubcommand: "list"
    )

    static let speakers = CLICommandSpec(
        name: "speakers",
        aliases: ["speaker"],
        summary: "List Built-in Voice speakers",
        subcommands: [CLICommandSpec(name: "list", aliases: ["ls"], summary: "List Built-in Voice speakers")],
        defaultSubcommand: "list"
    )

    static let modesCommand = CLICommandSpec(
        name: "modes",
        summary: "List the generation modes",
        subcommands: [CLICommandSpec(name: "list", aliases: ["ls"], summary: "List the generation modes and what each needs")],
        defaultSubcommand: "list"
    )

    static let languages = CLICommandSpec(
        name: "languages",
        aliases: ["language"],
        summary: "List the generation languages and their codes",
        subcommands: [CLICommandSpec(name: "list", aliases: ["ls"], summary: "List the languages --language accepts")],
        defaultSubcommand: "list"
    )

    static let deliveries = CLICommandSpec(
        name: "deliveries",
        aliases: ["delivery"],
        summary: "List delivery presets and their instructions",
        subcommands: [
            CLICommandSpec(
                name: "list", aliases: ["ls"], summary: "List delivery preset cells and the instruction each sends",
                options: [.flag("shipped-only", "one row per product preset, Neutral included, at its shipped tier")]
            ),
        ],
        defaultSubcommand: "list"
    )

    static let models = CLICommandSpec(
        name: "models",
        aliases: ["model"],
        summary: "Inventory and install models",
        subcommands: [
            CLICommandSpec(
                name: "list", aliases: ["ls"], summary: "List the contract's models and their install state",
                positionals: [CLIPositionalSpec("id", "show only this model")]
            ),
            CLICommandSpec(
                name: "status", summary: "List models with missing or stale files",
                positionals: [CLIPositionalSpec("id", "show only this model")]
            ),
            CLICommandSpec(
                name: "active", summary: "Show the package each mode uses, resolved as the app resolves it"
            ),
            CLICommandSpec(
                name: "verify", summary: "Check every installed file's size and SHA-256 against the catalog",
                discussion: "Reads every byte of each installed model (several GB); exits 1 (integrity_failed) when a file differs.",
                positionals: [CLIPositionalSpec("id", "verify only this model")]
            ),
            CLICommandSpec(
                name: "install", summary: "Download and verify a model into the shared store",
                positionals: [CLIPositionalSpec("id", "the model id to install (see `vocello models list`)", required: true)]
            ),
            CLICommandSpec(
                name: "install-recommended",
                summary: "Install the package each mode uses, as the app resolves it (see `models active`)",
                options: [.flag("plan", "list them and their download sizes; download nothing")]
            ),
            CLICommandSpec(
                name: "remove", summary: "Remove an installed model and the shared files only it used",
                discussion: "Refused while the Vocello app or another vocello engine runs, since either may have it loaded.",
                positionals: [CLIPositionalSpec("id", "the installed model id (see `vocello models list`)", required: true)]
            ),
            CLICommandSpec(
                name: "use", summary: "Choose the package a mode uses, as the app's Settings do",
                positionals: [
                    CLIPositionalSpec("mode", "custom | design | clone", required: true),
                    CLIPositionalSpec("variant", "speed | quality | automatic", required: true),
                ]
            ),
            CLICommandSpec(
                name: "prefer-lower-memory", summary: "Turn the app's \"Prefer lower-memory models\" on or off",
                positionals: [CLIPositionalSpec("state", "on | off", required: true)]
            ),
        ],
        defaultSubcommand: "list"
    )

    static let bench = CLICommandSpec(
        name: "bench",
        aliases: ["benchmark"],
        summary: "Drive the performance and quality matrix (internal)",
        usage: ["vocello bench [--modes custom,design,clone] [--variants speed,quality] [--lengths short,medium,long] [--warm 3] [options]"],
        options: [
            .value("modes", .list(modes), "list", "strict comma list of modes (default all)"),
            .value("variants", .list(variants), "list", "strict comma list of variants (default: every package the contract offers the requested modes)"),
            .value("lengths", .list(["short", "medium", "long"]), "list", "strict comma list of lengths (default all)"),
            .value("warm", .integer, "n", "warm repetitions per cell and length (default 3)"),
            .flag("no-cold", "requires dedicated prewarm with --delivery (unsupported on Metal 4)"),
            .value("voice", .text, "name", "(clone) saved voice name"),
            consent,
            .value("speaker", .text, "id", "(custom) exact Built-in Voice speaker id"),
            .value("voice-brief", .text, "text", "(design) voice brief"),
            .value("delivery", .text, "list", "add instruct-bearing cells; alone runs the default set", optional: true),
            .value("prosody-profile", .file, "path", "a calibrated prosody profile for the delivery analysis"),
            .flag("continue-delivery-failures", "with --delivery and --no-summary, keep typed failures and continue"),
            .value("label", .text, "id", "opaque 1-96 character run label"),
            .value("force-class", .choice(["8gb", "16gb", "high", "iphone"]), "tier", "run a constrained memory tier"),
            .value("telemetry", .choice(["off", "lightweight", "verbose"]), "level", "telemetry level (default verbose)"),
            .value("memory-qualification", .choice(["retained-memory-v1"]), "protocol", "require the retained-memory protocol"),
            .value("seed", .unsignedInteger, "n", "deterministic sampling seed applied to every take"),
            .flag("no-stream", "accumulate each result before decoding"),
            .flag("ttfc", "time CLI submission to the first stream event per cell"),
            .flag("keep", "append to existing diagnostics (default: clear first)"),
            .flag("force", "allow clearing even the real (non-debug) app data folder"),
            .flag("no-summary", "skip the aggregator and registry"),
            .value("run-id", .text, "id", "the run identity (default generated)", hidden: true),
            .value("codec-replay", .file, "take.json", "internal diagnostics: replay collected codes"),
            .value("take-sha256", .text, "digest", "the original take digest (--codec-replay)"),
            .value("codec-trace", .file, "trace.bin", "the collected binary trace (--codec-replay)"),
            .value("output-dir", .directory, "dir", "new untracked diagnostic output folder"),
            .value("script-file", .file, "path", "the original model-facing script (--codec-replay)"),
            .value("reference-wav", .file, "wav", "the canonical reference clip (--codec-replay)"),
            .value("codec-roundtrip", .file, "job.json", "internal diagnostics: resynthesize reference clips"),
            .value("codec-loop", .file, "job.json", "internal diagnostics: decode repeated codec spans"),
        ],
        internalTool: true,
        machineContract: false
    )

    static let help = CLICommandSpec(
        name: "help",
        summary: "Show help for a command",
        usage: ["vocello help [<command> [<subcommand>]]"],
        positionals: [CLIPositionalSpec("command", "the command to describe")]
    )

    static let version = CLICommandSpec(name: "version", summary: "Print the version")

    static let historyListOptions: [CLIOptionSpec] = [
        .value("mode", .choice(modes), "mode", "only takes of this mode"),
        .value("order", .choice(["newest", "oldest", "longest", "shortest", "mode"]), "order", "newest (default) | oldest | longest | shortest | mode"),
        .value("limit", .integer, "n", "rows to return, 1 to 500 (default 50)"),
    ]

    static let history = CLICommandSpec(
        name: "history",
        summary: "Read the app's History (read-only)",
        discussion: "Reads the History the Mac app owns in one short read-only transaction per command; it never migrates or writes it, and refuses a store from a newer Vocello (exit 78).",
        subcommands: [
            CLICommandSpec(name: "list", aliases: ["ls"], summary: "List takes, newest first; long-form segments follow their project",
                           options: historyListOptions),
            CLICommandSpec(name: "search", summary: "List takes whose text or voice contains the query",
                           options: historyListOptions,
                           positionals: [CLIPositionalSpec("query", "words to find in the text or voice", required: true)]),
            CLICommandSpec(name: "show", summary: "Show one take with its completion receipt",
                           positionals: [CLIPositionalSpec("id", "the take's History id", required: true)]),
            CLICommandSpec(name: "export", summary: "Copy one take's audio to a .wav file",
                           options: [
                               .value("out", .file, "wav", "the .wav file to write"),
                               .flag("replace", "overwrite an existing file (only once the copy is complete)"),
                           ],
                           positionals: [CLIPositionalSpec("id", "the take's History id", required: true)]),
        ],
        defaultSubcommand: "list"
    )

    static let settings = CLICommandSpec(
        name: "settings",
        summary: "Read and change the Mac app's settings",
        subcommands: [
            CLICommandSpec(name: "list", aliases: ["ls"], summary: "List every setting with its value"),
            CLICommandSpec(name: "get", summary: "Print one setting's value",
                           positionals: [CLIPositionalSpec("name", "a setting name from `vocello settings list`", required: true)]),
            CLICommandSpec(
                name: "set", summary: "Change one setting, as the app's Settings do",
                discussion: """
                autoplay and prefer-lower-memory take true or false; \
                output-folder an existing folder or default; variant.custom, variant.design and variant.clone \
                speed, quality or automatic. Consent and the interface language belong to the app.
                """,
                positionals: [
                    CLIPositionalSpec("name", "a setting name from `vocello settings list`", required: true),
                    CLIPositionalSpec("value", "its new value", required: true),
                ]
            ),
        ],
        defaultSubcommand: "list"
    )

    static let briefs = CLICommandSpec(
        name: "briefs",
        summary: "List Voice Design's starting briefs",
        subcommands: [
            CLICommandSpec(name: "list", aliases: ["ls"], summary: "List the starting briefs by position",
                           options: [.value("language", .text, "language", "the speech language to show them in (default english)")]),
        ],
        defaultSubcommand: "list"
    )

    static let doctor = CLICommandSpec(
        name: "doctor",
        summary: "Check the data folder, contract, catalog, models, memory and disk (no engine boot)"
    )

    static let capabilities = CLICommandSpec(
        name: "capabilities",
        summary: "Describe commands, options, codes and limits for agents",
        usage: ["vocello capabilities --json"]
    )

    static let completions = CLICommandSpec(
        name: "completions",
        summary: "Print a shell completion script",
        usage: ["vocello completions zsh|bash|fish"],
        positionals: [CLIPositionalSpec("shell", "zsh, bash or fish", required: true, value: .choice(CLICompletionShell.allCases.map(\.rawValue)))]
    )

    static let mcp = CLICommandSpec(
        name: "mcp",
        summary: "Serve Vocello to AI agents over the Model Context Protocol (stdio)",
        usage: [
            "vocello mcp [--allow-dir <folder[:folder…]>] [--max-queue <n>] [--allow-model-install] [--allow-voice-delete]",
            "vocello mcp --print-config claude-code|claude-desktop",
            "vocello mcp --self-test",
        ],
        discussion: """
        An MCP client starts it and speaks JSON-RPC on its stdin and stdout (the 2026-07-28 revision and \
        the initialize-era ones). Tools read the catalog, saved voices, models, settings and History, and \
        generate and enroll on one warm engine, one request at a time. Installing a model and deleting a \
        saved voice are offered only with their flags. Paths are absolute and stay inside <data>/outputs \
        and the --allow-dir folders; cloning needs confirmConsent per request.
        """,
        options: [
            .value("allow-dir", .directory, "folders",
                   "folders tools may read clips from and write audio to, besides <data>/outputs (several: separate with ':')"),
            .value("max-queue", .integer, "n", "engine requests that may wait behind the running one before engine_busy (default 4)"),
            .flag("allow-model-install", "offer install_model, which downloads model packages (several GB)"),
            .flag("allow-voice-delete", "offer delete_voice, which deletes a saved voice for good"),
            .value("print-config", .choice(["claude-code", "claude-desktop"]), "client",
                   "print the setup an MCP client needs to start this server, then exit"),
            .flag("self-test", "answer a scripted session in process (no engine starts) and report"),
        ] + engineOptions
    )

    public static let commands: [CLICommandSpec] = [
        generate, batch, run, history, voices, speakers, modesCommand, languages, deliveries, briefs, models, settings,
        doctor, capabilities, completions, mcp,
        bench, help, version,
    ]

    /// The spec at `path`, such as `["models", "install"]`.
    public static func spec(at path: [String], in tree: [CLICommandSpec] = commands) -> CLICommandSpec? {
        guard let first = path.first, let top = tree.first(where: { $0.name == first }) else { return nil }
        return path.dropFirst().reduce(Optional(top)) { spec, name in spec?.subcommand(named: name) }
    }
}
