EXEC     := NextNotes
## The everyday installed app must use optimized ASR and text matching. Debug's
## extra model-pass and name-scoring cost lands directly on the dictation tail.
## Developers can still opt into `make app CONFIG=debug`.
CONFIG   ?= release

## Build products live OUTSIDE this directory, for the same reason the .app does.
##
## ~/Desktop is iCloud/file-provider synced, and the provider mutates files inside
## .build while the compiler is using them — producing "input file was modified during
## the build" on random object files, and occasionally a wedged swift-frontend stuck at
## 0% CPU. Moving the scratch path to ~/Library/Caches (never synced) removes the race.
STAGE    ?= $(HOME)/Library/Caches/NextNotesBuild
SCRATCH  := $(STAGE)/scratch
RELEASE_SCRATCH ?= $(STAGE)/release-scratch
## Release builds keep their real scratch contents in this content-addressed
## cache on internal APFS; RELEASE_SCRATCH becomes a symlink to the matching
## entry so SwiftPM still sees the exact same logical --scratch-path string.
RELEASE_CACHE_ROOT ?= $(HOME)/Library/Caches/NextNotesBuild/release-cache
## Gate 1 sets RELEASE_CACHE_BYPASS=1 to force real Swift compilation and
## real compiler RSS measurement instead of a no-op cache hit.
RELEASE_CACHE_BYPASS ?= 0
TEST_SCRATCH := $(STAGE)/test-scratch
NEXTNOTES_RELEASE_TRIM ?= 0
## Recursive, not `:=`, so a target-specific `CONFIG := release` actually changes
## which binary and framework get copied. Immediate expansion would bake `debug`
## in at parse time and `make release` would ship yesterday's debug build.
BUILD    = $(SCRATCH)/$(CONFIG)/$(EXEC)
LLAMA_FRAMEWORK = $(SCRATCH)/$(CONFIG)/llama.framework

## The bundle is assembled and signed OUTSIDE this directory on purpose.
##
## This tree lives under ~/Desktop, which is iCloud/file-provider synced. The provider
## stamps com.apple.FinderInfo onto files inside an .app faster than we can strip them,
## and codesign hard-refuses anything carrying them ("resource fork, Finder information,
## or similar detritus not allowed"). `xattr -cr` immediately before signing is not enough
## — the provider re-stamps in between. Staging in ~/Library/Caches sidesteps it entirely.
GOOGLE_OAUTH_JSON ?= $(HOME)/Library/Application Support/NextNotesBuild/google-oauth-client.json
GOOGLE_OAUTH_PLIST ?= $(CONTENTS)/Info.plist
APPNAME  := Next Notes.app
## The staging bundle is **per make invocation**, not a fixed path.
##
## `app:` assembles it with `rm -rf` + a dozen `cp`s, and `install` (under
## `$(STAGE)/install.lock`) swaps it into /Applications and then deletes it. When both used
## one shared path, two concurrent `make install` runs interleaved their writes into the
## same directory *and* the winner's `rm -rf` deleted the loser's half-assembled bundle
## mid-`cp` — measured during the 2026-09-25 roadmap as three install failures in an hour,
## each of which can also install a plausible-but-wrong bundle (one run's binary, another's
## frameworks). A directory nobody else can name cannot be written by two processes.
##
## The suffix is **make's own pid**, read with `$(shell …)`. `$$` does not work here: in a
## variable assignment it expands to a literal `$`, so every invocation would share the
## directory named `install-$` — measured, the first version of this fix printed
## `built …/install-$/Next Notes.app` and staged into one shared path again. Every
## `$(shell)` child is parented to the same make, so `$$PPID` is that pid, and it is stable
## across expansions within one run and different between concurrent runs.
STAGE_RUN = $(STAGE)/install-$(shell printf %s $$PPID)
BUNDLE   := $(STAGE_RUN)/$(APPNAME)
CONTENTS := $(BUNDLE)/Contents
WEBRTC_LIB_DIR := $(STAGE)/webrtc/current

## TCC keys the Accessibility grant to the code signature, so an ad-hoc signature — which
## changes on every build — makes the user re-grant after every `make`. Signing with a
## stable Developer ID keeps the identity constant and the grant sticky. Falls back to
## ad-hoc ("-") on a machine without the cert.
LOCAL_SIGN_CN := Next Notes Local Signing

SIGN_ID := $(shell security find-identity -v -p codesigning 2>/dev/null \
             | grep "Developer ID Application" | head -1 | sed -E 's/.*"(.*)".*/\1/')

## Second choice: a stable self-signed certificate, created once by `make signing-cert`.
##
## This exists because ad-hoc ("-") is not merely unsigned, it is a *different identity on
## every build*: the signature is a hash of the binary, TCC stores a code-signing
## requirement next to each grant, and so Accessibility, Audio Recording and Notifications
## are all silently invalidated by every `make install`. The symptom lies — the toggle in
## System Settings still reads as on while the app is untrusted — and toggling it does not
## repair it, because the stored requirement is what is stale. A self-signed certificate is
## no more trusted than ad-hoc by Gatekeeper, but it is *constant*, so the grants stick.
ifeq ($(strip $(SIGN_ID)),)
SIGN_ID := $(shell security find-identity -v -p codesigning 2>/dev/null \
             | grep "$(LOCAL_SIGN_CN)" | head -1 | sed -E 's/.*"(.*)".*/\1/')
endif

ifeq ($(strip $(SIGN_ID)),)
SIGN_ID := -
endif

## What kind of identity we landed on. The release path uses this to decide whether a
## secure timestamp and the stricter entitlements file are legal: both assume a real
## Developer ID. A local or ad-hoc signature must keep `disable-library-validation`
## and `--timestamp=none`, or the bundled llama.framework will not load.
SIGN_KIND := adhoc
ifneq ($(findstring Developer ID Application,$(SIGN_ID)),)
SIGN_KIND := developer-id
else ifneq ($(SIGN_ID),-)
SIGN_KIND := local
endif

TIMESTAMP    := --timestamp=none
ENTITLEMENTS := Resources/$(EXEC).entitlements
STAMP_VERSION :=

## Disk image for GitHub Releases. The versioned name is what a human reads on the
## release page; `NextNotes.dmg` is the stable URL the website downloads from
## (`…/releases/latest/download/NextNotes.dmg`). Both are the same bytes.
## Do not use `$(...)` or `#` inside `$(shell ...)`. Make treats the first `)` as the
## end of the function and `#` as the start of a comment, which is how the first
## version of this line failed to parse.
VERSION ?= $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')
ifeq ($(strip $(VERSION)),)
VERSION := 0.1.0
endif
BUILD_NUMBER ?= $(shell git rev-list --count HEAD 2>/dev/null || echo 1)
DMG_STAGE    := $(STAGE)/dmg-root
DMG          := $(STAGE)/NextNotes-$(VERSION).dmg
DMG_STABLE   := $(STAGE)/NextNotes.dmg

.PHONY: all build test app run install selftest acceptance clean icon signing-cert release dmg webrtc-audio

all: app

webrtc-audio:
	@mkdir -p "$(STAGE)"
	@NEXTNOTES_WEBRTC_CACHE="$(STAGE)/webrtc" bash Tools/build-webrtc-audio.sh > "$(STAGE)/webrtc-build.log" 2>&1 || { cat "$(STAGE)/webrtc-build.log"; exit 1; }

SWIFT_RELEASE_JOBS ?= 3
SWIFT_BUILD_FLAGS ?= --jobs $(SWIFT_RELEASE_JOBS) -Xswiftc -no-whole-module-optimization
## Release trim is evaluated from the environment inside Package.swift. SwiftPM's
## shared manifest cache does not key on environment variables, so release builds
## must bypass it or a prior trim=0 manifest evaluation can leak into the build.
MANIFEST_CACHE_FLAG = $(if $(filter 1,$(NEXTNOTES_RELEASE_TRIM)),--manifest-cache none,)
clean-appledouble:
	@Scripts/clean-appledouble.sh

build: webrtc-audio
	@# Purge macOS AppleDouble (._*) sidecar files on exFAT/external drives before Clang/SwiftPM scans Sources/.
	@Scripts/clean-appledouble.sh --quiet
	@if [ "$(NEXTNOTES_RELEASE_TRIM)" = "1" ] && [ "$(RELEASE_CACHE_BYPASS)" != "1" ]; then \
		python3 Scripts/release-build-cache.py prepare \
			--repo-root "$(CURDIR)" \
			--scratch-path "$(SCRATCH)" \
			--cache-root "$(RELEASE_CACHE_ROOT)" \
			--config "$(CONFIG)" \
			--release-trim "$(NEXTNOTES_RELEASE_TRIM)" \
			--build-system native \
			--swift-build-flags "$(SWIFT_BUILD_FLAGS)"; \
	fi
	@if [ "$(NEXTNOTES_RELEASE_TRIM)" = "1" ] && [ "$(RELEASE_CACHE_BYPASS)" != "1" ] && [ -f "$(SCRATCH)/.nextnotes-cache-complete" ]; then \
		echo "CACHE HIT complete: reusing cached release artifacts for $(SCRATCH)"; \
	else \
		NEXTNOTES_RELEASE_TRIM=$(NEXTNOTES_RELEASE_TRIM) swift package resolve --scratch-path "$(SCRATCH)" >/dev/null 2>&1 || true; \
		Scripts/dedup-rust-eh.sh "$(SCRATCH)"; \
		NEXTNOTES_RELEASE_TRIM=$(NEXTNOTES_RELEASE_TRIM) swift build -c $(CONFIG) --build-system native --scratch-path "$(SCRATCH)" $(MANIFEST_CACHE_FLAG) $(SWIFT_BUILD_FLAGS); \
		python3 Tools/package-resource-accessors.py "$(SCRATCH)" "$(CONFIG)"; \
		if [ "$(NEXTNOTES_RELEASE_TRIM)" = "1" ] && [ "$(RELEASE_CACHE_BYPASS)" != "1" ]; then \
			python3 Scripts/release-build-cache.py mark-complete \
				--repo-root "$(CURDIR)" \
				--scratch-path "$(SCRATCH)" \
				--cache-root "$(RELEASE_CACHE_ROOT)" \
				--config "$(CONFIG)" \
				--release-trim "$(NEXTNOTES_RELEASE_TRIM)" \
				--build-system native \
				--swift-build-flags "$(SWIFT_BUILD_FLAGS)"; \
		fi; \
	fi

## Two suites, named explicitly rather than matched by one regex.
##
## --filter takes a regex, and a single pattern loose enough to catch both would also catch
## whatever gets added next — or miss it. Worse, a suite accidentally named
## SpokenFormsVectorTests would be swept up by "VectorTests" alone and appear to run until
## the day somebody renamed it. Each suite gets its own flag; SwiftPM ORs them.
test:
	@swift package resolve --scratch-path "$(TEST_SCRATCH)" >/dev/null 2>&1 || true
	@Scripts/dedup-rust-eh.sh "$(TEST_SCRATCH)"
	swift test --build-system native --scratch-path "$(TEST_SCRATCH)" --filter NextNotesCoreTests --filter VectorTests --filter SpokenFormsTests

## Regenerates AppIcon.icns from Tools/makeicon.swift. Not a dependency of `app` — the
## icon rarely changes and rendering 10 PNGs on every build is wasted time.
## Compiled with `OrbGeometry.swift` rather than run as a script, so the mark *is* the orb
## the app animates — same generator, same tuned constants — instead of a drawing of it that
## silently goes stale. `OrbGeometry` imports only CoreGraphics and Foundation and touches no
## `DS` token, which is what makes this possible.
icon:
	@swiftc -O -o "$(SCRATCH)/makeicon" \
		Tools/makeicon.swift \
		Sources/NextNotesOrbGeometry/OrbGeometry.swift
	@"$(SCRATCH)/makeicon"
	@iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
	@echo "wrote Resources/AppIcon.icns"

## Assemble a real .app bundle. TCC (microphone + Accessibility) keys on bundle identity
## and code signature, so the raw SwiftPM binary can't be used directly.
app: build
	@mkdir -p "$(STAGE_RUN)"
	@rm -rf "$(BUNDLE)"
	@mkdir -p "$(CONTENTS)/MacOS" "$(CONTENTS)/Resources" "$(CONTENTS)/Frameworks"
	@cp $(BUILD) "$(CONTENTS)/MacOS/$(EXEC)"
	@for resource in "$(SCRATCH)/$(CONFIG)"/*.bundle; do \
		if [ -d "$$resource" ]; then cp -R "$$resource" "$(CONTENTS)/Resources/"; fi; \
	done
	@cp -R "$(LLAMA_FRAMEWORK)" "$(CONTENTS)/Frameworks/"
	@cp "$(WEBRTC_LIB_DIR)/libNextNotesAEC.dylib" "$(WEBRTC_LIB_DIR)/libwebrtc-audio-processing-2.1.dylib" "$(CONTENTS)/Frameworks/"
	@mkdir -p "$(CONTENTS)/Resources/WebRTCAudio"
	@cp "$(WEBRTC_LIB_DIR)"/*LICENSE "$(WEBRTC_LIB_DIR)"/*PATENTS "$(CONTENTS)/Resources/WebRTCAudio/"
	@cp Vendor/WebRTCAudio/THIRD-PARTY-LICENSE "$(CONTENTS)/Resources/WebRTCAudio/"
	@cp Resources/Info.plist "$(CONTENTS)/Info.plist"
	@if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$(CONTENTS)/Resources/"; fi
	@# The Workspace CLI installer the Settings tab opens in Terminal. A resource rather
	@# than a string in Swift so the commands the user is asked to run are reviewable as a
	@# script; the app falls back to a one-line equivalent when running outside a bundle.
	@cp Resources/install-gws.sh "$(CONTENTS)/Resources/"
	@# The persona preset `persona.md` is seeded from. PersonaStore carries a compiled-in copy
	@# for bare binaries, and --selftest-persona fails if the two drift.
	@cp Resources/agent-persona-base.md "$(CONTENTS)/Resources/"
	@# Notion-style avatar parts (Felix Wong / Noto, CC0). See Resources/NotionAvatar/ATTRIBUTION.md.
	@cp -R Resources/NotionAvatar "$(CONTENTS)/Resources/"
	@cp -R Resources/MeetingEditor "$(CONTENTS)/Resources/"
	@# Open Peeps companion figures (Pablo Stanley, CC0). See Resources/OpenPeeps/ATTRIBUTION.md.
	@cp -R Resources/OpenPeeps "$(CONTENTS)/Resources/"
	@cp -R Resources/ThemeFonts "$(CONTENTS)/Resources/"
	@cp -R Resources/SmartTurnV31 "$(CONTENTS)/Resources/"
	@# The knowledge graph's ontology. Ontology.swift carries a compiled-in copy for bare
	@# binaries, and --selftest-extract fails if the two drift.
	@cp Resources/knowledge-ontology.yaml "$(CONTENTS)/Resources/"
	@cp Sources/SpeexEcho/LICENSE "$(CONTENTS)/Resources/SpeexDSP-LICENSE.txt"
	@# The app's own licence travels inside the bundle: an AGPL binary has to be able to
	@# point whoever received it at the terms it came under.
	@cp LICENSE "$(CONTENTS)/Resources/LICENSE.txt"
	@cp THIRD-PARTY-NOTICES.md "$(CONTENTS)/Resources/THIRD-PARTY-NOTICES.md"
	@chmod +x "$(CONTENTS)/Resources/install-gws.sh"
	@printf 'APPL????' > "$(CONTENTS)/PkgInfo"
	@$(MAKE) --no-print-directory google-oauth-plist STAGE_RUN="$(STAGE_RUN)" GOOGLE_OAUTH_PLIST="$(CONTENTS)/Info.plist"
	@# Belt and braces: the staging dir isn't synced, but the copied binary can still carry
	@# xattrs inherited from the synced .build directory.
	# SwiftPM may copy dependency resources read-only. Normalize only our staged
	# copy so metadata removal and signing never need to mutate shared caches.
	@chmod -R u+w "$(BUNDLE)"
	@xattr -cr "$(BUNDLE)"
	@install_name_tool -add_rpath "@executable_path/../Frameworks" "$(CONTENTS)/MacOS/$(EXEC)"
	@if [ "$(STAMP_VERSION)" = "1" ]; then \
		/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" "$(CONTENTS)/Info.plist"; \
		/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(BUILD_NUMBER)" "$(CONTENTS)/Info.plist"; \
		echo "stamped $(VERSION) ($(BUILD_NUMBER))"; \
	fi
	@codesign --force --sign "$(SIGN_ID)" --options runtime $(TIMESTAMP) \
		"$(CONTENTS)/Frameworks/llama.framework"
	@codesign --force --sign "$(SIGN_ID)" --options runtime $(TIMESTAMP) \
		"$(CONTENTS)/Frameworks/libwebrtc-audio-processing-2.1.dylib" "$(CONTENTS)/Frameworks/libNextNotesAEC.dylib"
	@codesign --force --sign "$(SIGN_ID)" \
		--entitlements "$(ENTITLEMENTS)" \
		--options runtime \
		$(TIMESTAMP) \
		"$(BUNDLE)"
	@echo "built $(BUNDLE)  [signed: $(SIGN_ID)]"
	@# Refresh the D-13 / D-14 evidence-gate report in the background. Detached, read-only,
	@# and unable to fail this build: it reads usage.jsonl and writes three files into
	@# ~/Library/Caches/NextNotesBuild/dictation-meetings/. The next agent reads
	@# gates-latest.txt instead of re-deriving the gate by hand.
	@if [ -x Scripts/dictation-gates.sh ]; then \
		nohup Scripts/dictation-gates.sh >/dev/null 2>&1 & \
	fi

## The D-13 / D-14 evidence-gate report, in the foreground, for when you want to read it now.
## `make app` already refreshes it in the background; this is the same script, attached.
gates:
	@NEXTNOTES_GATES_VERBOSE=1 Scripts/dictation-gates.sh
	@cat "$${NEXTNOTES_GATES_DIR:-$$HOME/Library/Caches/NextNotesBuild/dictation-meetings}/gates-latest.txt"

## Run the canonical installed copy, so LaunchServices never selects a stale
## cache bundle with the same identifier.
run: install

## Set OPEN=0 to install without launching (agents running self-tests must).
## A mid-`rm`/`cp` window used to leave `/Applications/Next Notes.app` without its
## executable: `open` then fails with kLSNoExecutableErr, and a concurrent direct
## binary launch under Cursor has aborted inside HIServices `_RegisterApplication`
## before any app code runs. The swap goes via a sibling `.new` bundle so
## LaunchServices never sees a half-deleted app.
##
## `install` publishes the staged bundle into /Applications under the same
## `$(STAGE)/install.lock` that `Scripts/run-selftest.sh` waits on, so a self-test never
## runs against a bundle that is mid-swap. The *staging* half needs no lock since
## `$(BUNDLE)` is per make invocation (see `STAGE_RUN`); the swap half does, because it
## touches the one path every self-test and every launch resolves.
OPEN ?= 1
INSTALL_LOCK := $(STAGE)/install.lock

## Ad-hoc signatures change on every rebuild, which resets the Accessibility grant.
## Installing to /Applications keeps the path stable and makes re-granting a one-click fix.
install: app
	@mkdir -p "$(STAGE)"
	@APPNAME="$(APPNAME)" EXEC="$(EXEC)" BUNDLE="$(BUNDLE)" STAGE="$(STAGE)" OPEN="$(OPEN)" \
		Scripts/with-install-lock.sh "$(INSTALL_LOCK)" \
		bash Scripts/install-bundle.sh

## Agent entry point for self-tests. Never opens the GUI from make.
##   make selftest SELFTEST_ARGS='--selftest-graph-layout'
##   make selftest SELFTEST_ARGS='--via-open --selftest-systemaudio'
## Prefer `Scripts/run-selftest.sh …` directly when embedding in agent shells.
SELFTEST_ARGS ?=
selftest:
	@Scripts/run-selftest.sh $(SELFTEST_ARGS)

## Tiered acceptance over the whole self-test catalogue. Never builds and never installs:
## it drives the installed bundle through `Scripts/run-selftest.sh`, which waits on the
## install lock, and prints one PASS/SKIP/FAIL line per tier plus a reason for every
## failure or skip. CORE failures make it exit non-zero; a CORE skip is reported but
## never counts as a pass. See Scripts/acceptance.sh for the membership and the
## accounting rules.
##   make acceptance                     # all three tiers (the EXPERIMENTAL sweep is long)
##   make acceptance TIER=core           # release blockers only
##   make acceptance --dry-run           # print the manifest; run nothing
##   make acceptance ARGS='--only ui-strings'
## The `+` keeps `--dry-run` working: make's own -n prints the recipe but does not run
## it, and the script only receives --dry-run when make was actually asked to dry-run.
acceptance:
	+@Scripts/acceptance.sh $(if $(TIER),--tier $(TIER)) $(if $(filter n,$(MAKEFLAGS)),--dry-run) $(ARGS)

## Release configuration of the same bundle `make app` builds. Stamps the version from
## the current git tag (or 0.1.0 if there isn't one). Does not pass `-DPAID_BUILD` —
## that flag is the paid-product boundary in the local roadmap/todo/PAID-RELEASE.md plan, and a source-built
## or GitHub-hosted DMG is still the free app.
##
## A Developer ID switches on a secure timestamp and drops `disable-library-validation`,
## because both halves are then signed with the same Team ID. Without one, this is a
## release-optimized binary that Gatekeeper will still refuse to open from a download.
release: CONFIG := release
release: SCRATCH := $(RELEASE_SCRATCH)
release: NEXTNOTES_RELEASE_TRIM := 1
release: STAMP_VERSION := 1
ifeq ($(SIGN_KIND),developer-id)
release: TIMESTAMP := --timestamp
release: ENTITLEMENTS := Resources/$(EXEC).release.entitlements
endif
release: app

## Wrap the release bundle in a drag-to-Applications disk image. The image lives under
## ~/Library/Caches, not in the repo — committing a 50 MB binary per tag would bloat
## git permanently; GitHub Releases is where it is published.
dmg: release
	@rm -rf "$(DMG_STAGE)"
	@mkdir -p "$(DMG_STAGE)"
	@cp -R "$(BUNDLE)" "$(DMG_STAGE)/"
	@ln -s /Applications "$(DMG_STAGE)/Applications"
	@rm -f "$(DMG)" "$(DMG_STABLE)"
	@hdiutil create \
		-srcfolder "$(DMG_STAGE)" \
		-volname "Next Notes" \
		-fs HFS+ \
		-format UDZO \
		-ov \
		"$(DMG)"
	@cp "$(DMG)" "$(DMG_STABLE)"
	@shasum -a 256 "$(DMG)" | awk '{print $$1 "  NextNotes-$(VERSION).dmg"}' > "$(DMG).sha256"
	@if [ "$(SIGN_KIND)" = "developer-id" ]; then \
		codesign --force --sign "$(SIGN_ID)" --timestamp "$(DMG)"; \
		codesign --force --sign "$(SIGN_ID)" --timestamp "$(DMG_STABLE)"; \
	fi
	@echo "built $(DMG)"
	@ls -lh "$(DMG)"
	@cat "$(DMG).sha256"

## Creates the stable self-signed certificate the signing block above looks for.
##
## Run once per machine. It is additive and reversible: delete "Next Notes Local Signing"
## from Keychain Access to undo it. Gatekeeper trusts it no more than ad-hoc — the point is
## only that it does not change between builds, so a TCC grant given once keeps applying.
signing-cert:
	@if security find-identity -v -p codesigning | grep -q "$(LOCAL_SIGN_CN)"; then \
		echo "already present: $(LOCAL_SIGN_CN)"; \
	else \
		echo "Creating a self-signed code-signing certificate."; \
		echo "Keychain Access will open. Choose:"; \
		echo "  Certificate Type: Code Signing"; \
		echo "  Name:             $(LOCAL_SIGN_CN)"; \
		echo "  Let me override defaults: not needed"; \
		open -a "Certificate Assistant" 2>/dev/null || \
		  open "/System/Library/CoreServices/Applications/Certificate Assistant.app" 2>/dev/null || \
		  echo "Open Keychain Access > Certificate Assistant > Create a Certificate."; \
	fi

clean:
	@rm -rf .build "$(STAGE)" "$(SCRATCH)"

## Local model bake-off (PL-02): cycles every installed candidate through the existing
## self-tests, one at a time, and writes Tests/Reports/floor/<date>-bakeoff.{md,jsonl}.
## Guardrails are in shared/model-guardrails.json. Never changes saved model choices; it
## needs the agent-relay gate and a machine `heavy` claim (or --allow-contended).
##   make bench-models BENCH_ARGS='--dry-run'
##   make bench-models BENCH_ARGS='--quick --models minicpm,qwen3,apple --roles agent,cleanup'
BENCH_ARGS ?=
.PHONY: bench-models
bench-models:
	@python3 -B Scripts/model-bench.py $(BENCH_ARGS)

# Inject only into the built plist; values never cross stdout or process arguments.
.PHONY: google-oauth-plist
google-oauth-plist:
	@python3 -c 'import json,plistlib,pathlib,sys,stat,re; source=pathlib.Path(sys.argv[1]).expanduser(); target=pathlib.Path(sys.argv[2]); stage=pathlib.Path(sys.argv[3]); run=pathlib.Path(sys.argv[4]); expected=run/"Next Notes.app"/"Contents"/"Info.plist"; repo=pathlib.Path.cwd().resolve(); exec("try:\n if not re.fullmatch(\"install-[0-9]+\",run.name) or run.parent.resolve()!=stage.resolve() or stage.resolve().is_relative_to(repo): raise ValueError()\n if target.absolute()!=expected.absolute() or target.absolute()!=target.resolve(): raise ValueError()\n entry=target.lstat()\n if not stat.S_ISREG(entry.st_mode) or entry.st_nlink!=1 or not (expected.parent/\"MacOS\"/\"$(EXEC)\").is_file(): raise ValueError()\n if source.is_file():\n  client=json.loads(source.read_bytes())[\"installed\"]\n  identifier=client[\"client_id\"]; secret=client[\"client_secret\"]\n  if not isinstance(identifier,str) or not identifier.endswith(\".apps.googleusercontent.com\") or not isinstance(secret,str) or not secret: raise ValueError()\n  info=plistlib.loads(target.read_bytes())\n  info[\"NextNotesGoogleClientID\"]=identifier\n  info[\"NextNotesGoogleClientSecret\"]=secret\n  target.write_bytes(plistlib.dumps(info))\nexcept Exception:\n sys.exit(\"Google sign-in could not be added to the built app.\")")' "$(GOOGLE_OAUTH_JSON)" "$(GOOGLE_OAUTH_PLIST)" "$(STAGE)" "$(STAGE_RUN)"

# Self-test release build (opt-in: includes #if DEBUG || NEXTNOTES_SELFTEST suites)
selftest-app:
	$(MAKE) app SWIFT_BUILD_FLAGS="$(SWIFT_BUILD_FLAGS) -Xswiftc -DNEXTNOTES_SELFTEST"

# CI merge gate: modular tests, benchmark harness build check, static ratchets, BENCHMARKS.md freshness
.PHONY: ci selftest-app clean-appledouble
ci:
	@echo "=== Running CI merge gate ==="
	@Scripts/clean-appledouble.sh --quiet
	@swift package resolve --scratch-path "$(SCRATCH)" >/dev/null 2>&1 || true
	@Scripts/dedup-rust-eh.sh "$(SCRATCH)"
	swift test --disable-sandbox --build-system native --scratch-path "$(SCRATCH)" --filter NextNotesCoreTests --filter VectorTests --filter SpokenFormsTests
	cd Benchmarks/BenchmarksHarness && swift build --disable-sandbox
	@echo "Checking RunLoop.main.run ratchet in shipping Sources/NextNotes (must be 0)..."
	@test $$(grep -rn "RunLoop\.main\.run" Sources/NextNotes --exclude="*SelfTest*" --exclude="*Probe*" --exclude="*Benchmark*" | wc -l) -eq 0
	@echo "Checking retired engines ban in Package.swift and shipping Sources/NextNotes..."
	@! grep -q "mlx-audio-swift" Package.swift
	@! grep -rnE "mlx-audio-swift|Kokoro|Whistle|Parakeet.*Redux|Qwen3-ASR|Qwen3-TTS" Sources/NextNotes --exclude="*SelfTest*" --exclude="*Probe*" --exclude="*Benchmark*" --exclude="*LiveEval*"
	@echo "Checking all SelfTest/Probe/LiveEval files have balanced #if DEBUG || NEXTNOTES_SELFTEST ... #endif gating..."
	@python3 Scripts/check-selftest-gating.py --check-release-trim config/release-trim-excludes.txt
	@echo "Checking no shipping Swift file exceeds 1,000 LOC..."
	@python3 -c 'import pathlib, sys; root=pathlib.Path("Sources"); bad=[(str(p), len(p.read_text(encoding="utf-8", errors="ignore").splitlines())) for p in sorted(root.rglob("*.swift")) if not any(k in p.name for k in ("SelfTest","Probe","LiveEval")) and len(p.read_text(encoding="utf-8", errors="ignore").splitlines()) > 1000]; sys.exit("Oversized shipping files (>1000 LOC): " + str(bad)) if bad else print("All shipping Swift files <= 1,000 LOC.")'
	@echo "Checking ALL shipping files have 0 direct SelfTest.isRunning/requested references..."
	@python3 -c 'import pathlib, re, sys; root=pathlib.Path("Sources"); bad=[(str(p), i+1) for p in sorted(root.rglob("*.swift")) if not p.name.startswith("._") and not any(k in p.name for k in ("SelfTest","Probe","LiveEval")) and p.name not in ("SelfTestSupport.swift","AppStorageEnvironment.swift","AppRuntimeEnvironment.swift") for i, ln in enumerate(p.read_text(encoding="utf-8", errors="ignore").splitlines()) if not ln.lstrip().startswith("//") and re.search(r"(?<![A-Za-z0-9_.])SelfTest\.(?:isRunning|requested)(?![A-Za-z0-9_])", ln)]; sys.exit("Shipping files referencing SelfTest: " + str(bad[:10])) if bad else print("PASS: 0 shipping files reference SelfTest.isRunning/requested.")'
	@echo "Checking BENCHMARKS.md is up to date..."
	@python3 Scripts/generate-benchmarks-md.py --check
	@if command -v actionlint >/dev/null 2>&1; then actionlint; else echo "SKIP: actionlint not installed locally"; fi
	@if command -v gitleaks >/dev/null 2>&1; then gitleaks detect --no-git --source .; else echo "SKIP: gitleaks not installed locally"; fi
	@if command -v zizmor >/dev/null 2>&1; then zizmor .github/workflows; else echo "SKIP: zizmor not installed locally"; fi
	@echo "=== CI checks passed ==="

.PHONY: verify-gates
verify-gates:
	@STAGE="$(STAGE)" RELEASE_SCRATCH="$(RELEASE_SCRATCH)" bash Scripts/verify-roadmap-01-gates.sh
