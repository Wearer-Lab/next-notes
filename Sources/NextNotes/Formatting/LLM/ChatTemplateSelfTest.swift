#if DEBUG || NEXTNOTES_SELFTEST
import Foundation
import llama

/// `--selftest-chat-template` (P0-04): per-family templates and control-token survival.
///
/// Six cases. Detection, rendering and the runtime's family renderer are pure. The last two
/// open a vocabulary `vocab_only` — weights are never loaded and nothing is written — so the
/// planner decode can be asked about real control tokens:
///
/// 1. detection for the six families plus `unsupported`;
/// 2. exact rendering for each family, and Gemma never falls back to ChatML;
/// 3. `NotesModelRuntime.render(forFamily:)`, the helper the runtime calls, uses the family;
/// 4. S1-mini's `<|im_end|>` survives `LlamaHelpers.piece(renderSpecial: true)` and the
///    planner decode (`NotesModelRuntime.plannerPiece`);
/// 5. MiniCPM5 (G N3): the control-token delimiters of a native call survive the planner
///    decode, and render as "" without the flag;
/// 6. `CHAT_TEMPLATE_OK` / `CHAT_TEMPLATE_FAILED`.
@MainActor
enum ChatTemplateSelfTest {
    private static let probeMessages: [LLMChatMessage] = [.init(role: .user, content: "U")]

    /// The failures, without the final marker. `runSelfTest()` prints it for a Bool
    /// registration; exactly one of the two is used.
    static func run() async -> [String] {
        var failures: [String] = []
        failures += detectionFailures()
        failures += renderingFailures()
        failures += runtimeFamilyFailures()
        failures += await streamOutputFailures()
        let s1Mini = await s1MiniControlTokenFailures()
        failures += s1Mini
        let miniCPM5 = await miniCPM5Failures()
        failures += miniCPM5
        return failures
    }

    static func runSelfTest() async -> Bool {
        let failures = await run()
        for failure in failures { SelfTest.diagnostic("chat-template · \(failure)") }
        SelfTest.diagnostic(
            failures.isEmpty
                ? "CHAT_TEMPLATE_OK: 6 families detected and rendered; control tokens survive planner decode"
                : "CHAT_TEMPLATE_FAILED: \(failures.count) problem(s)")
        return failures.isEmpty
    }

    /// V2 corrects V1's erroneous visible EOF-tail loss expectation. Both frozen
    /// versions are retained under Tests/Reports/thinking-stream-producer-v2.
    /// Same decoded-piece fixture before and after this repair. Inspect both
    /// individual callbacks and the completed stream; do not scrub either in the test.
    private static func streamOutputFailures() async -> [String] {
        var failures: [String] = []
        var checks = 0
        func check(_ name: String, _ family: ChatTemplateFamily, _ pieces: [String],
                   _ expected: String, forbidden: [String] = [], renderSpecial: Bool = true) async {
            checks += 1
            var callbacks: [String] = []
            do {
                for try await piece in NotesModelRuntime.streamPiecesForTesting(pieces, family: family, renderSpecial: renderSpecial) {
                    callbacks.append(piece)
                }
            } catch {
                failures.append("stream \(name): unexpected error \(error)")
            }
            let actual = callbacks.joined()
            if actual.utf8.elementsEqual(expected.utf8) == false {
                failures.append("stream \(name): \(quoted(actual)), expected \(quoted(expected))")
            }
            if callbacks.contains(where: { piece in forbidden.contains(where: { piece.contains($0) }) }) {
                failures.append("stream \(name): forbidden text reached a callback")
            }
        }
        let families: [ChatTemplateFamily] = [
            .chatmlThinking, .chatml, .minicpm5, .llama3, .gemma, .gemma4, .unsupported,
        ]
        let plain = "  Café e\u{301} 👩🏽‍💻\n2 < 3; <literal> & \"quoted\".\n"
        let miniTool = "<function name=\"x\"><param name=\"k\">v</param></function>"
        let qwenTool = "<tool_call>{\"name\":\"x\",\"arguments\":{}}</tool_call>"
        for family in families {
            await check("plain-\(family.rawValue)", family, plain.map(String.init), plain)
            await check("tools-\(family.rawValue)", family, (miniTool + qwenTool).map(String.init), miniTool + qwenTool)
            for marker in ChatTemplate.controlMarkers(family) {
                for split in 1..<marker.count {
                    let pieces = ["Before", String(marker.prefix(split)), String(marker.dropFirst(split)), "After"]
                    let expected = marker == ChatTemplate.stopMarker(family) || marker == "<think>" || marker == "<|channel>"
                        ? "Before" : "BeforeAfter"
                    await check("marker-\(family.rawValue)-\(marker)-\(split)", family, pieces, expected,
                                forbidden: [marker])
                }
            }
            if !ChatTemplate.stopMarker(family).isEmpty {
                await check("stop-and-tail-\(family.rawValue)", family,
                            ["Answer" + ChatTemplate.stopMarker(family) + "ignored", "ignored"], "Answer")
            }
        }
        for family in [ChatTemplateFamily.chatmlThinking, .chatml, .minicpm5, .gemma4] {
            let source = "<think>PRIVATE</think>Answer"
            for split in 0...source.count {
                await check("thinking-\(family.rawValue)-\(split)", family,
                            [String(source.prefix(split)), String(source.dropFirst(split))], "Answer",
                            forbidden: ["PRIVATE", "<think>", "</think>"])
            }
            await check("one-character-\(family.rawValue)", family, source.map(String.init), "Answer")
            await check("unfinished-\(family.rawValue)", family, ["Before<think>", "PRIVATE", "</thi"], "Before")
            await check("multiple-\(family.rawValue)", family,
                        ["A<think>PRIVATE</think>B<think>PRIVATE</think>C"], "ABC")
            await check("stray-close-\(family.rawValue)", family, ["</thi", "nk>Answer"], "Answer")
            await check("thinking-tools-\(family.rawValue)", family,
                        ["<think>PRIVATE</think>" + miniTool + qwenTool], miniTool + qwenTool)
        }
        // Gemma's thought channel closes with <channel|>; <|think|> itself is a
        // system switch, not the beginning of an output block.
        let gemmaThought = "<|channel>thought\nPRIVATE\n<channel|>Answer"
        for split in 0...gemmaThought.count {
            await check("gemma-thought-\(split)", .gemma4,
                        [String(gemmaThought.prefix(split)), String(gemmaThought.dropFirst(split))],
                        "Answer", forbidden: ["PRIVATE", "thought", "<|channel>", "<channel|>"])
        }
        await check("gemma-character-thought", .gemma4, gemmaThought.map(String.init), "Answer")
        await check("gemma-switch", .gemma4, ["<|think|>Answer"], "Answer")
        await check("gemma-unfinished", .gemma4, ["Before<|channel>thought\nPRIVATE"], "Before")
        await check("nested", .minicpm5,
                    ["<think>PRIVATE<think>PRIVATE</think>PRIVATE</think>Answer"], "Answer")
        await check("interleaved-gemma", .gemma4,
                    ["<think>PRIVATE<|channel>thought\nPRIVATE</think>PRIVATE<channel|>Answer"], "Answer")
        // V1 expected "Answer" here and incorrectly rewarded visible byte loss.
        await check("truncated-opening", .minicpm5, ["Answer<thi"], "Answer<thi")
        await check("lone-angle-eof", .minicpm5, ["<"], "<")
        await check("comparison-eof", .minicpm5, ["2 ", "<"], "2 <")
        // Every proper control prefix is ordinary text once EOF rules out completion.
        for family in families {
            for prefix in Set(ChatTemplate.controlMarkers(family).flatMap { marker in
                (1..<marker.count).map { String(marker.prefix($0)) }
            }).sorted() {
                await check("visible-prefix-eof-\(family.rawValue)-\(prefix)", family,
                            ["Answer", prefix], "Answer" + prefix)
            }
            if !ChatTemplate.stopMarker(family).isEmpty {
                await check("non-special-prefix-eof-\(family.rawValue)", family,
                            ["Answer", String(ChatTemplate.stopMarker(family).dropLast())],
                            "Answer" + String(ChatTemplate.stopMarker(family).dropLast()),
                            renderSpecial: false)
                await check("non-special-stop-\(family.rawValue)", family,
                            ["A", ChatTemplate.stopMarker(family), "ignored<"], "A",
                            renderSpecial: false)
            }
        }
        await check("non-special-literal-thinking", .minicpm5,
                    ["A<think>PRIVATE</think>B<"], "A<think>PRIVATE</think>B<",
                    renderSpecial: false)
        await check("unclosed-hidden-prefix", .minicpm5,
                    ["A<think>", "PRIVATE<"], "A", forbidden: ["PRIVATE", "<"])
        await check("unclosed-channel-prefix", .gemma4,
                    ["A<|channel>", "thought PRIVATE<chan"], "A", forbidden: ["PRIVATE", "<"])

        // Synchronous callback position, using the very producer called by the
        // scheduled native loop. Joined streams alone cannot detect delayed release.
        func checkProgress(_ name: String, _ pieces: [String], _ progress: [String],
                           _ finished: String, eofCallbacks: [String]) {
            checks += 1
            var output = ChatTemplateStreamOutput(family: .minicpm5, renderSpecial: true)
            var callbacks: [String] = []
            for (index, piece) in pieces.enumerated() {
                output.consume(piece, yield: { callbacks.append($0) })
                let actual = callbacks.joined()
                if actual != progress[index] {
                    failures.append("stream \(name) piece \(index): \(quoted(actual)), expected \(quoted(progress[index]))")
                }
            }
            let beforeEOF = callbacks.count
            output.finish(yield: { callbacks.append($0) })
            if callbacks.joined() != finished || Array(callbacks.dropFirst(beforeEOF)) != eofCallbacks {
                failures.append("stream \(name) EOF: \(quoted(callbacks.joined())), callbacks \(Array(callbacks.dropFirst(beforeEOF))); expected \(quoted(finished)), callbacks \(eofCallbacks)")
            }
            let afterEOF = callbacks
            output.finish(yield: { callbacks.append($0) })
            if callbacks != afterEOF { failures.append("stream \(name): finish emitted twice") }
        }
        checkProgress("release-disproved-prefix", ["A<", "x", "B"],
                      ["A", "A<x", "A<xB"], "A<xB", eofCallbacks: [])
        checkProgress("release-visible-prefix-at-eof", ["A<"], ["A"], "A<", eofCallbacks: ["<"])
        checkProgress("release-lone-angle-at-eof", ["<"], [""], "<", eofCallbacks: ["<"])
        checkProgress("hide-unclosed-tail-at-eof", ["A<think>", "PRIVATE</thi"],
                      ["A", "A"], "A", eofCallbacks: [])
        checkProgress("stop-discards-tail-at-eof", ["A<|im_end|>ignored<", "B"],
                      ["A", "A"], "A", eofCallbacks: [])
        SelfTest.diagnostic("CHAT_TEMPLATE_STREAM: \(checks) cases, \(failures.count) failures; decoded pieces -> producer callbacks -> completed stream")
        return failures
    }

    // MARK: - Detection

    private static func detectionFailures() -> [String] {
        let cases: [(template: String, architecture: String?, expected: ChatTemplateFamily)] = [
            ("{{- '<|turn>system\n' -}}…{{- '<|turn>model\n' -}}", nil, .gemma4),
            ("<start_of_turn>user", nil, .gemma),
            ("<|start_header_id|>", nil, .llama3),
            ("<|im_start|>… enable_thinking …<think>", nil, .chatmlThinking),
            ("<|im_start|>assistant\n", "qwen3", .chatml),
            ("<|ifm|im_start|>", nil, .unsupported),
        ]
        var failures: [String] = []
        for entry in cases {
            let actual = ChatTemplate.detect(
                template: entry.template, architecture: entry.architecture)
            if actual != entry.expected {
                failures.append(
                    "detect(\(quoted(String(entry.template.prefix(40))))) = \(actual.rawValue), "
                        + "expected \(entry.expected.rawValue)")
            }
        }
        return failures
    }

    // MARK: - Rendering

    private static func renderingFailures() -> [String] {
        let expected: [(family: ChatTemplateFamily, prompt: String)] = [
            (.gemma4, "<|turn>system\nS<turn|>\n<|turn>user\nU<turn|>\n<|turn>model\n"),
            (.llama3, "<|start_header_id|>system<|end_header_id|>\n\nS<|eot_id|>"
                + "<|start_header_id|>user<|end_header_id|>\n\nU<|eot_id|>"
                + "<|start_header_id|>assistant<|end_header_id|>\n\n"),
            (.gemma, "<start_of_turn>user\nS\n\nU<end_of_turn>\n<start_of_turn>model\n"),
            (.chatml, "<|im_start|>system\nS<|im_end|>\n<|im_start|>user\nU<|im_end|>\n"
                + "<|im_start|>assistant\n"),
            (.chatmlThinking, "<|im_start|>system\nS<|im_end|>\n<|im_start|>user\nU<|im_end|>\n"
                + "<|im_start|>assistant\n<think>\n\n</think>\n\n"),
            (.minicpm5, "<|im_start|>system\nS<|im_end|>\n<|im_start|>user\nU<|im_end|>\n"
                + "<|im_start|>assistant\n<think>\n\n</think>\n\n"),
        ]
        var failures: [String] = []
        for entry in expected {
            let rendered = ChatTemplate.render(entry.family, system: "S", messages: probeMessages)
            if rendered != entry.prompt {
                failures.append(
                    "render(\(entry.family.rawValue)) = \(quoted(rendered)), "
                        + "expected \(quoted(entry.prompt))")
            }
            if (entry.family == .gemma || entry.family == .gemma4), rendered.contains("<|im_start|>") {
                failures.append("render(\(entry.family.rawValue)) fell back to ChatML")
            }
        }
        return failures
    }

    // MARK: - The runtime's renderer

    private static func runtimeFamilyFailures() -> [String] {
        var failures: [String] = []
        let rendered = NotesModelRuntime.render(
            forFamily: .gemma4, system: "S", messages: probeMessages)
        if rendered.contains("<|im_start|>") {
            failures.append("NotesModelRuntime.render(forFamily: .gemma4) produced ChatML")
        }
        let viaTemplate = ChatTemplate.render(.gemma4, system: "S", messages: probeMessages)
        if rendered != viaTemplate {
            failures.append("NotesModelRuntime.render(forFamily:) and ChatTemplate.render disagree")
        }
        return failures
    }

    // MARK: - Special tokens, live

    /// Case 4: S1-mini's vocabulary knows `<|im_end|>` as one special token, and both the
    /// explicit `renderSpecial: true` call and the planner decode return it literally.
    private static func s1MiniControlTokenFailures() async -> [String] {
        guard S1MiniModels.spec.isDownloaded else {
            SelfTest.diagnostic(
                "S1MINI_ABSENT: S1-mini is not downloaded, so the special-token case was skipped")
            return []
        }
        await LlamaBackend.shared.initialize()
        guard let failures = withVocabulary(
            at: S1MiniModels.spec.fileURL,
            { (vocabulary: OpaquePointer) -> [String] in
                var failures: [String] = []
                guard let tokens = try? LlamaHelpers.tokenize(
                    "<|im_end|>", vocabulary: vocabulary),
                    tokens.count == 1, let token = tokens.first
                else {
                    failures.append("S1-mini: “<|im_end|>” did not tokenize to exactly one token")
                    return failures
                }
                let rendered = LlamaHelpers.piece(
                    token, vocabulary: vocabulary, renderSpecial: true)
                if rendered != "<|im_end|>" {
                    failures.append(
                        "S1-mini: piece(renderSpecial: true) rendered \(quoted(rendered)), "
                            + "expected “<|im_end|>”")
                }
                let planner = NotesModelRuntime.plannerPiece(token, vocabulary: vocabulary)
                if planner != "<|im_end|>" {
                    failures.append(
                        "S1-mini: the planner decode rendered \(quoted(planner)), "
                            + "expected “<|im_end|>”")
                }
                return failures
            })
        else {
            return ["S1-mini: its vocabulary could not be opened"]
        }
        return failures
    }

    /// Case 5: MiniCPM5's two pure markers outrank ChatML and ask for an explicit BOS, and a
    /// live native call keeps its `<function …>` / `<param …>` delimiters through the
    /// planner decode (G N3).
    private static func miniCPM5Failures() async -> [String] {
        var failures: [String] = []
        if ChatTemplate.detect(
            template: "{{ bos_token }}<|im_start|>…<function name=",
            architecture: "llama") != .minicpm5 {
            failures.append("detect(template with <function name=) was not minicpm5")
        }
        if ChatTemplate.detect(
            template: nil, architecture: "llama", preTokenizer: "minicpm5") != .minicpm5 {
            failures.append("detect(preTokenizer: minicpm5) was not minicpm5")
        }
        if !ChatTemplate.needsExplicitBOS(
            template: "{{ bos_token }}<|im_start|>", vocabularyAddsBOS: false) {
            failures.append(
                "needsExplicitBOS is false for a template that starts with {{ bos_token }}")
        }
        if ChatTemplate.needsExplicitBOS(
            template: "{{ bos_token }}<|im_start|>", vocabularyAddsBOS: true) {
            failures.append("needsExplicitBOS is true for a vocabulary that already adds BOS")
        }

        guard let url = miniCPM5FileURL() else {
            SelfTest.diagnostic(
                "MINICPM5_ABSENT: no MiniCPM5 file in \(ModelSpec.directory.path), "
                    + "so the control-token case was skipped")
            return failures
        }
        await LlamaBackend.shared.initialize()
        guard let live = withVocabulary(
            at: url,
            { (vocabulary: OpaquePointer) -> [String] in
                miniCPM5LiveFailures(vocabulary: vocabulary)
            })
        else {
            failures.append(
                "MiniCPM5: \(url.lastPathComponent) could not be opened vocabulary-only")
            return failures
        }
        return failures + live
    }

    private static func miniCPM5LiveFailures(vocabulary: OpaquePointer) -> [String] {
        let call = "<function name=\"x\"><param name=\"k\">v</param></function>"
        guard let tokens = try? LlamaHelpers.tokenize(call, vocabulary: vocabulary) else {
            return ["MiniCPM5: the native call could not be tokenized"]
        }
        var failures: [String] = []
        // Native tokenizer/piece rendering feeds the same callback producer as the stream.
        let hiddenTurn = "<think>PRIVATE</think>Answer" + call
        if let pieces = try? LlamaHelpers.tokenize(hiddenTurn, vocabulary: vocabulary, addSpecial: false) {
            var output = ChatTemplateStreamOutput(family: .minicpm5, renderSpecial: true)
            var callbacks: [String] = []
            for token in pieces {
                output.consume(NotesModelRuntime.plannerPiece(token, vocabulary: vocabulary),
                               yield: { callbacks.append($0) })
            }
            output.finish(yield: { callbacks.append($0) })
            if !callbacks.joined().utf8.elementsEqual(("Answer" + call).utf8) {
                failures.append("MiniCPM5 native stream producer: " + quoted(callbacks.joined()))
            }
            if callbacks.contains(where: { $0.contains("PRIVATE") }) {
                failures.append("MiniCPM5 native stream producer: reasoning reached a callback")
            }
        } else {
            failures.append("MiniCPM5: hidden-turn fixture could not be tokenized")
        }
        let delimiters: [(id: llama_token, marker: String)] = [
            (18, "<function"),
            (20, "<param"),
            (21, "</param>"),
            (19, "</function>"),
        ]
        for delimiter in delimiters {
            guard tokens.contains(delimiter.id) else {
                failures.append(
                    "MiniCPM5: token id \(delimiter.id) is missing from the tokenized native call")
                continue
            }
            let rendered = NotesModelRuntime.plannerPiece(delimiter.id, vocabulary: vocabulary)
            if rendered != delimiter.marker {
                failures.append(
                    "MiniCPM5: plannerPiece(\(delimiter.id)) = \(quoted(rendered)), "
                        + "expected \(quoted(delimiter.marker))")
            }
        }
        if tokens.contains(18) {
            // The loss this task fixes: without the planner flag a control token is "".
            let stripped = LlamaHelpers.piece(18, vocabulary: vocabulary, renderSpecial: false)
            if !stripped.isEmpty {
                failures.append(
                    "MiniCPM5: piece(18, renderSpecial: false) = \(quoted(stripped)), "
                        + "expected a control token to render as empty")
            }
        }
        return failures
    }

    // MARK: - Helpers

    /// Opens a model's vocabulary only and frees it before returning: no weights, no
    /// contexts, nothing left resident.
    private static func withVocabulary<T>(
        at url: URL, _ body: (OpaquePointer) -> T
    ) -> T? {
        var parameters = llama_model_default_params()
        parameters.vocab_only = true
        parameters.n_gpu_layers = 0
        guard let model = llama_model_load_from_file(url.path, parameters),
              let vocabulary = llama_model_get_vocab(model)
        else { return nil }
        defer { llama_model_free(model) }
        return body(vocabulary)
    }

    /// The MiniCPM5 file by name, read-only, so the case runs without the library store
    /// having to select it.
    private static func miniCPM5FileURL() -> URL? {
        let directory = ModelSpec.directory
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: directory.path)
        else { return nil }
        guard let name = names.first(where: {
            $0.localizedCaseInsensitiveContains("MiniCPM5") && $0.lowercased().hasSuffix(".gguf")
        }) else { return nil }
        return directory.appendingPathComponent(name)
    }

    private static func quoted(_ text: String) -> String {
        "“\(text)”"
    }
}
#endif
