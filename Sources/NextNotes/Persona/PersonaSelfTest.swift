#if DEBUG || NEXTNOTES_SELFTEST
import Foundation

/// `--selftest-persona`: the assembled prompt for every Agent path, with persona and memory
/// character counts against the plan's budgets. No model, no network, no microphone.
///
/// Production prompt accessors read `PersonaStore.shared`, which under a self-test is a
/// per-process temporary directory — the user's `persona.md` is never read or written.
@MainActor
enum PersonaSelfTest {
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        // MARK: The store, in its own temporary directory.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NextNotesSelfTest-persona-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersonaStore(directory: directory)
        check("store path escaped the temporary directory",
              store.fileURL.path.hasPrefix(directory.path))
        let sharedIsolated = !PersonaStore.shared.fileURL.path
            .hasPrefix(AppIdentity.applicationSupportDirectory.path)
        check("the shared store is not isolated under a self-test", sharedIsolated)
        check("a fresh store was not seeded from the base preset", store.text() == PersonaStore.baseText)
        check("seeding did not write persona.md", FileManager.default.fileExists(atPath: store.fileURL.path))
        if let bundled = PersonaStore.bundledBaseText {
            check("Resources/agent-persona-base.md and the compiled-in preset have drifted",
                  bundled == PersonaStore.builtInBaseText)
            print("PERSONA_BASE bundled resource present (\(bundled.count) chars)")
        } else {
            print("PERSONA_BASE no bundled resource; using compiled-in preset")
        }
        let baseCard = PersonaStore.shortCard(of: PersonaStore.baseText)
        // The card keeps the paragraph's own line breaks, so the prose is folded before it
        // is compared: "instead of\nguessing." is not the sentence "instead of guessing.".
        let baseCardProse = baseCard.kept.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // The preset never names the Agent: the name comes from `agent-identity.json`
        // through `AgentGrounding`, so a hardcoded name here would fight the user's choice.
        check("the base preset names the Agent",
              !baseCardProse.contains("Next Notes") && !PersonaStore.baseText.contains("Next Notes"))
        check("the base preset's short card is not its first paragraph",
              baseCardProse.hasPrefix("You are a warm, personal agent")
                && baseCardProse.hasSuffix("instead of guessing.") && !baseCard.isTruncated)
        check("the base preset's short card lost the care sentence",
              baseCardProse.contains("lead with kindness"))

        let edited = "You are Juniper. Call me Serge.\n\nSpeak warmly."
        do { try store.save(edited) } catch { failures.append("save failed: \(error)") }
        let reopened = PersonaStore(directory: directory)
        check("an edited persona was overwritten by seeding", reopened.text() == edited)
        check("short card is not the first paragraph", reopened.shortCard() == "You are Juniper. Call me Serge.")
        check("full persona lost its second paragraph", reopened.fullPersona().contains("Speak warmly."))
        do { try reopened.resetToBase() } catch { failures.append("reset failed: \(error)") }
        check("Reset to base did not restore the preset", reopened.text() == PersonaStore.baseText)

        let longFirst = String(repeating: "Brisk and exact. ", count: 40)   // 680 chars
        let longBody = String(repeating: "Detail about tone and names. ", count: 100)  // 2,900 chars
        let long = longFirst + "\n\n" + longBody
        do { try store.save(long) } catch { failures.append("long save failed: \(error)") }
        let full = PersonaStore.fullCard(of: store.text())
        let card = PersonaStore.shortCard(of: store.text())
        check("full cap exceeded (\(full.kept.count))", full.kept.count <= PersonaStore.fullLimit && full.isTruncated)
        check("short-card cap exceeded (\(card.kept.count))",
              card.kept.count <= PersonaStore.shortCardLimit && card.isTruncated)
        check("truncation touched the file", store.text() == long)
        check("short card crossed into the second paragraph", !card.kept.contains("Detail about tone"))

        let disabled = PersonaStore(directory: directory, isEnabled: { false })
        check("a disabled persona still reached a prompt",
              AgentPromptContext.assemble(.toolLoop, rules: "Rule.", personaStore: disabled).persona.isEmpty
                && disabled.shortCard().isEmpty)

        // MARK: Budgets, including memory, on a store with an over-long persona.
        let oversizedMemory = String(repeating: "m", count: 5_000)
        for path in AgentPromptPath.allCases {
            let context = AgentPromptContext.assemble(path, rules: "Fixed rule.", memory: oversizedMemory,
                                                      capabilities: "Tools: none.", personaStore: store)
            let budget = path.budget
            check("\(path.rawValue) persona over budget (\(context.personaCharacters)/\(budget.personaLimit))",
                  context.personaCharacters <= budget.personaLimit)
            check("\(path.rawValue) memory over budget (\(context.memoryCharacters)/\(budget.memoryLimit))",
                  context.memoryCharacters <= budget.memoryLimit)
            switch budget.persona {
            case .none:
                check("\(path.rawValue) carries a persona", context.persona.isEmpty)
            case .shortCard:
                check("\(path.rawValue) is not the short card", context.persona == card.kept)
            case .full:
                check("\(path.rawValue) is not the full persona", context.persona == full.kept)
            }
            if path == .acpAgent {
                check("ACP agents receive prompt text", context.system.isEmpty)
            } else {
                check("\(path.rawValue) rules do not end with the override line",
                      context.rules.hasSuffix(AgentPromptContext.overrideLine))
                check("\(path.rawValue) sections are out of order", inOrder(context))
            }
        }

        // P4-08: floors plus the real frozen-cache -> assembled prompt consumer.
        for path in AgentPromptPath.allCases {
            for window in [nil, 4_096, 8_192] as [Int?] {
                check("P4-08 unchanged floor \(path.rawValue) \(window ?? 0)",
                      path.memoryLimit(contextTokens: window) == path.budget.memoryLimit)
            }
            let expected = path.budget.memoryLimit == 0 ? 0 : 6_553
            check("P4-08 reader scales \(path.rawValue)", path.memoryLimit(contextTokens: 32_768) == expected)
            let large = path.budget.memoryLimit == 0 ? 0 : 52_428
            check("P4-08 large reader \(path.rawValue)", path.memoryLimit(contextTokens: 262_144) == large)
        }
        let wide = AgentPromptContext.assemble(.meetingAssistant, rules: "R", memory: oversizedMemory,
                                              contextTokens: 32_768, personaStore: store)
        check("P4-08 explicit meeting memory reaches 5000", wide.memoryCharacters == 5_000)
        let cache = MemorySnapshotCache(isEnabled: { true })
        cache.freeze(profile: (1...8).map { "Profile \($0) " + String(repeating: "p", count: 240) },
                     notes: (1...14).map { "Note \($0) " + String(repeating: "n", count: 240) })
        let cached = AgentPromptContext.assemble(.toolLoop, rules: "R", contextTokens: 32_768,
                                                personaStore: store, memorySnapshot: cache)
        check("P4-08 actual frozen cache no longer clips before wider assembly", cached.memoryCharacters >= 5_000
            && cached.memoryCharacters <= 6_553 && cached.memory.contains("Note 14"))
        let floorCached = AgentPromptContext.assemble(.toolLoop, rules: "R", contextTokens: 8_192,
                                                     personaStore: store, memorySnapshot: cache)
        check("P4-08 frozen cache floor unchanged", floorCached.memoryCharacters <= 3_400
            && floorCached.memoryCharacters == cache.text(for: .toolLoop).count)
        let profile = AgentPromptContext.assemble(.meetingAssistant, rules: "R", contextTokens: 32_768,
                                                  personaStore: store, memorySnapshot: cache)
        check("P4-08 larger profile consumer still excludes notes", profile.memoryCharacters > 600
            && profile.memory.contains("Profile 8") && !profile.memory.contains("Note"))
        let offCache = MemorySnapshotCache(isEnabled: { false })
        offCache.freeze(profile: ["Disabled owned fact"], notes: [])
        check("P4-08 disabled cache stays empty at large windows",
              AgentPromptContext.assemble(.toolLoop, rules: "R", contextTokens: 262_144,
                  personaStore: store, memorySnapshot: offCache).memoryCharacters == 0)

        // MARK: Every production path, through its real accessor.
        //
        // The edit goes through the shared store only when that store is the per-process
        // temporary one. A self-test that ran against the live file would overwrite the
        // person's own persona, which is theirs and owes the preset nothing.
        let shared = PersonaStore.shared
        if sharedIsolated {
            try? shared.save(PersonaStore.baseText + "\nCall the user Serge. Your name is Juniper.\n")
        } else {
            failures.append("the shared persona store is not isolated; the Juniper edit was skipped")
        }
        let sharedFull = shared.fullPersona()
        let sharedCard = shared.shortCard()
        check("shared store did not pick up the edit", sharedFull.contains("Juniper"))

        // The planner prompt is fitted to a request now, so the fixture has a request: one
        // that names several classes, which is the shape that carries the most sections.
        let plannerManifest = AgentCapabilityManifestBuilder.build(
            .live(reader: .agentRole), request: "what's on my calendar and any new email")
        let tools = RealtimeAgent.plannableTools()
        let productionPaths: [(name: String, path: AgentPromptPath, system: String)] = [
            ("voice answer (Apple)", .voiceAnswer, LocalVoiceSplitResponse.answerInstructions),
            ("voice delivery (Apple)", .voiceAnswer, AgentDeliveryPrompts.resultInstructions(carriedOver: false)),
            ("voice route (Apple)", .voiceRoute, LocalVoiceSplitResponse.routeInstructions),
            ("voice turn instructions (coordinator)", .voiceAnswer, VoiceConversationCoordinator.systemPrompt),
            ("tool loop first pass, voice", .toolLoop, RealtimeAgent.voiceRoutingSystem(voice: true)),
            ("tool loop first pass, typed", .toolLoop, RealtimeAgent.voiceRoutingSystem(voice: false)),
            ("model turn, voice", .toolLoop, RealtimeAgent.modelTurnSystem(voice: true)),
            ("tool planner, voice", .toolLoop, RealtimeAgent.plannerSystem(manifest: plannerManifest, voice: true)),
            ("tool planner, typed", .toolLoop, RealtimeAgent.plannerSystem(manifest: plannerManifest, voice: false)),
            ("ask the local model", .localModel, RealtimeAgent.localModelSystem),
            ("meeting assistant", .meetingAssistant, AgentPrompts.system),
            ("knowledge ask", .knowledgeAsk, KnowledgeAsker.systemPrompt),
        ]
        for entry in productionPaths {
            let budget = entry.path.budget
            let expected = switch budget.persona {
            case .none: ""
            case .shortCard: sharedCard
            case .full: sharedFull
            }
            let personaCount = expected.count
            print("""
                PERSONA_PATH \(entry.name) [\(entry.path.rawValue)] \
                persona=\(personaCount)/\(budget.personaLimit) (\(budget.persona.rawValue)) \
                memory=0/\(budget.memoryLimit) (\(budget.memoryScope)) system=\(entry.system.count) chars
                ----
                \(entry.system)
                ----
                """)
            check("\(entry.name) persona over budget", personaCount <= budget.personaLimit)
            switch budget.persona {
            case .none:
                check("\(entry.name) carries the persona", !entry.system.contains("Juniper")
                      && !entry.system.contains(sharedCard))
            case .shortCard:
                check("\(entry.name) does not start with the short card", entry.system.hasPrefix(sharedCard))
                check("\(entry.name) carries more than the short card",
                      !entry.system.contains("Keep spoken replies") && !entry.system.contains("Juniper"))
            case .full:
                check("\(entry.name) does not start with the full persona", entry.system.hasPrefix(sharedFull))
            }
            if let personaEnd = expected.isEmpty ? entry.system.startIndex : entry.system.range(of: expected)?.upperBound,
               let override = entry.system.range(of: AgentPromptContext.overrideLine) {
                check("\(entry.name) rules precede the persona", personaEnd <= override.lowerBound)
            } else {
                check("\(entry.name) has no override line", false)
            }
            // The Agent's name comes from `agent-identity.json` through `AgentGrounding`;
            // a prompt that hardcodes one fights the name the user chose.
            check("\(entry.name) hardcodes the Agent's name", !entry.system.contains("Next Notes"))
        }
        check("the planner's tool inventory is not after the rules",
              isAfterOverride(RealtimeAgent.plannerSystem(manifest: plannerManifest, voice: false), "Available tools:"))

        // The trap: the coordinator's instructions must be what the split answer stage hears.
        check("VoiceConversationCoordinator.systemPrompt is not the production answer prompt",
              VoiceConversationCoordinator.systemPrompt == LocalVoiceSplitResponse.answerInstructions)
        let facts = LLMChatMessage(role: .system, content: "Application facts: fixture.")
        // The production answer stage is handed the utterance behind the marker; a bare
        // question is refused by `answerPlan` on purpose, so the fixture carries it.
        let plan = LocalVoiceSplitResponse.answerPlan(
            system: VoiceConversationCoordinator.systemPrompt,
            messages: [facts, .init(role: .user, content: "Latest user speech:\nHello?")])
        check("the split answer plan ignores the coordinator's instructions",
              plan?.instructions.hasPrefix(sharedCard) == true
                && plan?.instructions.hasSuffix("Application facts: fixture.") == true)
        let route = LocalVoiceSplitResponse.routePlan(messages: [facts, .init(role: .user, content: "Hello?")])
        check("the route plan carries the persona or facts",
              route.map { !$0.instructions.contains(sharedCard) && !$0.instructions.contains("fixture") } == true)

        // The care eval assembles against its own throwaway store. The shared store's
        // directory is removed only once the isolation check proved it is the per-process
        // temporary one: the line this replaced deleted whatever `PersonaStore.shared`
        // pointed at, which under a broken check is the person's own persona folder.
        // P1-04: the persona text must not instruct a form. The paragraph that did —
        // "Add below: the name you want the Agent to use, what it should call you" — is
        // onboarding copy inside the model's instructions, and the model filled the form in
        // and read it back as its answer on two different models across all 30 eval cases.
        // Pinned on the *text* so it cannot come back quietly, and on the guard so the guard
        // is known to fire on the shape that actually came back.
        let personaLower = PersonaStore.builtInBaseText.lowercased()
        check("the persona text still tells the model to produce a card",
              !personaLower.contains("add below")
                  && !personaLower.contains("what it should call you")
                  && !personaLower.contains("how it should sound"))
        for (reply, shouldFire) in [
            ("Agent Name: Friend\nWhat it should call you: Serge", true),
            ("How it should sound: warm and personal", true),
            // No card label, so the guard stays quiet. This is the Apple run's "I'm Will,
            // your friendly helper", which is the same *smell* and a different defect: a
            // model paraphrasing the persona rather than reading a blank. Watching for one
            // would make this guard fire on honest sentences.
            ("I am your friend on this Mac.", false),
            ("You have a standup at 9:30 and a budget review at 2.", false),
            ("Your name is not important here; the file is.", false),
            ("I found Pricing 2026.pdf in your Documents folder.", false),
        ] {
            check("recital guard on \(String(reply.prefix(28))) is \(shouldFire)",
                  PersonaStore.isCardRecital(reply) == shouldFire)
        }

        failures += PersonaCareEval.failures()
        if sharedIsolated {
            try? FileManager.default.removeItem(at: shared.fileURL.deletingLastPathComponent())
        }
        for failure in failures { print("PERSONA_WRONG: \(failure)") }
        print(failures.isEmpty ? "PERSONA_OK" : "PERSONA_FAILED")
        return failures.isEmpty
    }

    private static func inOrder(_ context: AgentPromptContext) -> Bool {
        let system = context.system
        var cursor = system.startIndex
        // `now` last, and last by design: P4-01 put it after the cacheable prefix, so a
        // check that accepted it anywhere would be accepting a block that throws the prefix
        // cache away on every turn.
        for section in [context.persona, context.rules, context.memory, context.capabilities,
                        context.skills, context.now] where !section.isEmpty {
            guard let range = system.range(of: section, range: cursor..<system.endIndex) else { return false }
            cursor = range.upperBound
        }
        return true
    }

    private static func isAfterOverride(_ system: String, _ marker: String) -> Bool {
        guard let override = system.range(of: AgentPromptContext.overrideLine),
              let found = system.range(of: marker) else { return false }
        return override.upperBound <= found.lowerBound
    }
}
#endif
