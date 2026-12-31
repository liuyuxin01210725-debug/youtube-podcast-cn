PYTHON := $(shell if [ -x .venv/bin/python ]; then echo .venv/bin/python; else echo python3; fi)

.PHONY: test test-public test-podcast test-translation-offline test-tts test-extract-display test-continue-ux test-point-listen test-player-listen-note-ui test-books shengjian-source-gate shengjian-before-claim-ready
.PHONY: test-scroll-regress shengjian-require-remote-tip shengjian-sign-iphoneos shengjian-build-gate test-shengjian-build-audio

test: test-public test-podcast test-translation-offline test-tts test-extract-display test-continue-ux test-point-listen test-player-listen-note-ui test-books test-shengjian-build-audio shengjian-source-gate
	@$(PYTHON) -m unittest tests.test_studio_server tests.test_studio_inbox tests.test_studio_books tests.test_studio_ads tests.test_studio_progress tests.test_studio_push_iphone tests.test_studio_lenses tests.test_studio_articles tests.test_studio_extract
	@$(PYTHON) -m unittest tests.test_shengjian_remote_tip
	@bash -n install.sh bin/podcast-cn.sh bin/setup-podcast-diarization.sh bin/setup-podcast-model.sh bin/setup-podcast-deepseek.sh bin/setup-podcast-qwen.sh bin/tts-cn.sh bin/setup-studio.sh bin/中文播客工作台.command
	@echo "All tests passed."

test-public:
	@python3 tests/test_public_package.py

test-podcast:
	@$(PYTHON) tests/test_podcast_captions.py
	@$(PYTHON) tests/test_diarization_core.py
	@$(PYTHON) tests/test_diarization_cache.py
	@$(PYTHON) tests/test_diarization_runtime.py
	@$(PYTHON) tests/test_diarization_regression.py
	@$(PYTHON) tests/test_temporary_audio.py
	@$(PYTHON) tests/test_podcast_cn.py

test-translation-offline:
	@$(PYTHON) -I -B tests/run_translation_checks.py

test-tts:
	@$(PYTHON) -m unittest \
		tests.test_tts_cn \
		tests.test_tts_backends \
		tests.test_tts_cache

# 播放页「点星开始提炼」与已就绪要点的竞态。无 swiftc 时跳过（Xcode 里用 xcrun swiftc）。
test-extract-display:
	@SWIFTC=$$(command -v swiftc || true); \
	if [ -z "$$SWIFTC" ] && command -v xcrun >/dev/null 2>&1; then \
		SWIFTC=$$(xcrun --find swiftc 2>/dev/null || true); \
	fi; \
	if [ -z "$$SWIFTC" ]; then \
		if [ "$${SHENGJIAN_REQUIRE_SWIFTC:-}" = 1 ]; then \
			echo "swiftc not found; 装机/宣称可听前不能跳过提炼探针" >&2; \
			exit 1; \
		fi; \
		echo "swiftc not found; skip extract display checks"; \
	else \
		"$$SWIFTC" -parse-as-library -o /tmp/extract-display-checks \
			ios/PrivateListen/PrivateListen/ExtractionModels.swift \
			ios/PrivateListen/PrivateListen/ExtractSchemaMap.swift \
			ios/PrivateListen/PrivateListen/MockExtractor.swift \
			ios/PrivateListen/PrivateListen/ExtractDisplay.swift \
			ios/PrivateListen/PrivateListenTests/ExtractDisplayChecks.swift && \
		/tmp/extract-display-checks; \
	fi

# 资料库「继续播放」与筛选条：短播回库后是刚听的那集、只留一条、左滑、听这段不写 ListenMark。
test-continue-ux:
	@SWIFTC=$$(command -v swiftc || true); \
	if [ -z "$$SWIFTC" ] && command -v xcrun >/dev/null 2>&1; then \
		SWIFTC=$$(xcrun --find swiftc 2>/dev/null || true); \
	fi; \
	if [ -z "$$SWIFTC" ]; then \
		if [ "$${SHENGJIAN_REQUIRE_SWIFTC:-}" = 1 ]; then \
			echo "swiftc not found; 装机/宣称可听前不能跳过继续播放探针" >&2; \
			exit 1; \
		fi; \
		echo "swiftc not found; skip continue ux probe"; \
	else \
		"$$SWIFTC" -parse-as-library -o /tmp/continue-ux-probe \
			ios/PrivateListen/PrivateListen/ContinueListening.swift \
			ios/PrivateListen/PrivateListenTests/ContinueUXProbe.swift && \
		/tmp/continue-ux-probe && \
		"$$SWIFTC" -parse-as-library -o /tmp/library-list-probe \
			ios/PrivateListen/PrivateListen/LibraryStore.swift \
			ios/PrivateListen/PrivateListen/LibrarySnapshot.swift \
			ios/PrivateListen/PrivateListen/PendingTranscript.swift \
			ios/PrivateListen/PrivateListen/Episode.swift \
			ios/PrivateListen/PrivateListen/DiscoverCatalog.swift \
			ios/PrivateListen/Shared/InboxDrop.swift \
			ios/PrivateListen/PrivateListen/ContinueListening.swift \
			ios/PrivateListen/PrivateListen/OSSConfig.swift \
			ios/PrivateListen/PrivateListen/OSSLibraryClient.swift \
			ios/PrivateListen/PrivateListen/OSSEpisodePuller.swift \
			ios/PrivateListen/PrivateListen/ArtworkImageValidator.swift \
			ios/PrivateListen/PrivateListen/LibraryShelf.swift \
			ios/PrivateListen/PrivateListenTests/LibraryListProbe.swift && \
		/tmp/library-list-probe; \
	fi

test-player-listen-note-ui:
	@$(PYTHON) -m unittest discover -s tests -p test_player_listen_note_ui_policy.py
	@SWIFTC=$$(command -v swiftc || true); \
	if [ -z "$$SWIFTC" ] && command -v xcrun >/dev/null 2>&1; then \
		SWIFTC=$$(xcrun --find swiftc 2>/dev/null || true); \
	fi; \
	if [ -z "$$SWIFTC" ]; then \
		if [ "$${SHENGJIAN_REQUIRE_SWIFTC:-}" = 1 ]; then \
			echo "swiftc not found; 装机/宣称可听前不能跳过播放和听后感探针" >&2; exit 1; \
		fi; \
		echo "swiftc not found; python mirror already covered player/listen-note UI policy"; \
	else \
		"$$SWIFTC" -parse-as-library -o /tmp/player-playback-policy-probe \
			ios/PrivateListen/PrivateListen/ContinueListening.swift \
			ios/PrivateListen/PrivateListen/PlayerPlaybackPolicy.swift \
			ios/PrivateListen/PrivateListenTests/PlayerPlaybackPolicyProbe.swift && \
		/tmp/player-playback-policy-probe && \
		"$$SWIFTC" -parse-as-library -o /tmp/listen-note-editor-policy-probe \
			ios/PrivateListen/PrivateListen/ListenNoteEditorPolicy.swift \
			ios/PrivateListen/PrivateListen/ListenNoteStore.swift \
			ios/PrivateListen/PrivateListen/ListenAlongNoteStore.swift \
			ios/PrivateListen/PrivateListen/ListenNoteDownstream.swift \
			ios/PrivateListen/PrivateListen/ListenNoteCompat.swift \
			ios/PrivateListen/PrivateListen/Episode.swift \
			ios/PrivateListen/PrivateListen/DiscoverCatalog.swift \
			ios/PrivateListen/PrivateListenTests/ListenNoteEditorPolicyProbe.swift && \
		/tmp/listen-note-editor-policy-probe; \
	fi


# Native execution of the App's real catalog and disk commit paths.
.PHONY: test-library-snapshot test-guide-index-banner
test-library-snapshot:
	@tmp=$$(mktemp -d "$${TMPDIR:-/tmp}/shengjian-snapshot-probe.XXXXXX") && \
	trap 'rm -rf "$$tmp"' EXIT && \
	mkdir -p "$$tmp/adapter-payloads" "$$tmp/adapter-docs" && \
	printf 'adapter-audio' > "$$tmp/adapter-payloads/output.mp3" && \
	printf '{"body":"adapter"}' > "$$tmp/adapter-payloads/document.json" && \
	printf '{}' > "$$tmp/adapter-payloads/source-identity.json" && \
	printf '{}' > "$$tmp/adapter-payloads/render-identity.json" && \
	printf '{"id":"ep-adapter"}' > "$$tmp/adapter-payloads/episode.json" && \
	python3.12 scripts/push_staging_adapter.py --documents "$$tmp/adapter-docs" --tx adapter-tx-1 --id ep-adapter --title "Adapter Episode" --payloads "$$tmp/adapter-payloads" && \
	python3.12 -m unittest tests.test_push_staging_adapter && \
	swiftc $(SNAPSHOT_SWIFTFLAGS) -parse-as-library -o "$$tmp/library-snapshot" \
		ios/PrivateListen/PrivateListen/LibraryStore.swift \
		ios/PrivateListen/PrivateListen/LibrarySnapshot.swift \
		ios/PrivateListen/PrivateListen/Episode.swift \
		ios/PrivateListen/PrivateListen/DiscoverCatalog.swift \
		ios/PrivateListen/PrivateListen/PendingTranscript.swift \
		ios/PrivateListen/Shared/InboxDrop.swift \
		ios/PrivateListen/PrivateListen/ContinueListening.swift \
		ios/PrivateListen/PrivateListen/OSSConfig.swift \
		ios/PrivateListen/PrivateListen/OSSLibraryClient.swift \
		ios/PrivateListen/PrivateListen/OSSEpisodePuller.swift \
		ios/PrivateListen/PrivateListen/ArtworkImageValidator.swift \
		ios/PrivateListen/PrivateListen/NortonDeviceFourProbe.swift \
		ios/PrivateListen/PrivateListenUnitTests/LibrarySnapshotChecks.swift \
		ios/PrivateListen/PrivateListenTests/LibrarySnapshotProbe.swift && \
	"$$tmp/library-snapshot" --adapter-documents "$$tmp/adapter-docs" $(if $(MIGRATION_FIXTURE),--migration-fixture "$(MIGRATION_FIXTURE)") $(if $(SNAPSHOT_FIXTURE_DOCUMENTS),"$(SNAPSHOT_FIXTURE_DOCUMENTS)")

# 第四十八关：导读页顶部提示——无点段 / 点段读不出时同一句「暂不支持跳听，以下仅供阅读。」；正常可读点段无提示。
# macOS 用 App 原依赖全集编译；Linux 没有 AVFoundation / CryptoKit，用 scripts/guide_index_banner_linux_stubs.swift 同模块替身。
test-guide-index-banner:
	@SWIFTC=$$(command -v swiftc || true); \
	if [ -z "$$SWIFTC" ] && command -v xcrun >/dev/null 2>&1; then \
		SWIFTC=$$(xcrun --find swiftc 2>/dev/null || true); \
	fi; \
	if [ -z "$$SWIFTC" ]; then \
		echo "swiftc not found; skip guide index banner swift checks (python wiring test still runs)"; \
	else \
		tmp=$$(mktemp -d) && \
		if [ "$$(uname -s)" = Darwin ]; then \
			"$$SWIFTC" -parse-as-library -o "$$tmp/checks" \
				ios/PrivateListen/PrivateListen/ExtractionModels.swift \
				ios/PrivateListen/PrivateListen/ExtractSchemaMap.swift \
				ios/PrivateListen/PrivateListen/MockExtractor.swift \
				ios/PrivateListen/PrivateListen/ExtractDisplay.swift \
				ios/PrivateListen/PrivateListen/ContinueListening.swift \
				ios/PrivateListen/PrivateListen/PointListening.swift \
				ios/PrivateListen/PrivateListen/PlayerReading.swift \
				ios/PrivateListen/PrivateListen/ListenPicks.swift \
				ios/PrivateListen/PrivateListen/EpisodePresentationPolicy.swift \
				ios/PrivateListen/PrivateListen/ExtractStore.swift \
				ios/PrivateListen/PrivateListen/Episode.swift \
				ios/PrivateListen/PrivateListen/LibrarySnapshot.swift \
				ios/PrivateListen/PrivateListen/LibraryStore.swift \
				ios/PrivateListen/PrivateListen/DiscoverCatalog.swift \
				ios/PrivateListen/PrivateListen/PendingTranscript.swift \
				ios/PrivateListen/PrivateListen/OSSConfig.swift \
				ios/PrivateListen/PrivateListen/OSSLibraryClient.swift \
				ios/PrivateListen/PrivateListen/OSSEpisodePuller.swift \
				ios/PrivateListen/PrivateListen/ArtworkImageValidator.swift \
				ios/PrivateListen/Shared/InboxDrop.swift \
				ios/PrivateListen/PrivateListen/GuideIndexBanner.swift \
				ios/PrivateListen/PrivateListenTests/GuideIndexBannerChecks.swift || exit 1; \
		else \
			for f in ExtractionModels ExtractSchemaMap ExtractDisplay PointListening MockExtractor GuideIndexBanner; do \
				sed -E 's/^import (CryptoKit|AVFoundation)$$/\/\/ import \1 (linux stub)/' ios/PrivateListen/PrivateListen/$$f.swift > "$$tmp/$$f.swift"; \
			done && \
			"$$SWIFTC" -parse-as-library -o "$$tmp/checks" "$$tmp"/*.swift \
				scripts/guide_index_banner_linux_stubs.swift \
				ios/PrivateListen/PrivateListenTests/GuideIndexBannerChecks.swift || exit 1; \
		fi && \
		"$$tmp/checks" fixtures/guide-index-banner; rc=$$?; rm -rf "$$tmp"; exit $$rc; \
	fi
	@$(PYTHON) -m unittest tests.test_guide_index_banner_wiring

# 点段跳听：实际本地音频绑定 + PL-D* + seek/播放完成边界；AVFoundation 验证需要 macOS。
test-point-listen:
	@if [ "$$(uname -s)" != Darwin ] || ! command -v swiftc >/dev/null 2>&1; then \
		if [ "$${SHENGJIAN_REQUIRE_SWIFTC:-}" = 1 ]; then \
			echo "point-listen checks require macOS + swiftc; 装机门禁不能跳过" >&2; exit 1; \
		fi; \
		echo "skip point-listen audio checks (requires macOS + swiftc)"; \
	else \
		tmp=$$(mktemp -d) || exit 1; trap 'rm -rf "$$tmp"' EXIT; \
		$(PYTHON) -B scripts/article_listen_pipeline.py package --job fixtures/article-listen/kin-mini --out "$$tmp/kin" > /dev/null && \
		cp fixtures/article-listen/kin-mini/audio/output.mp3 "$$tmp/kin/output.mp3" && \
		swiftc -parse-as-library -o "$$tmp/checks" \
		ios/PrivateListen/PrivateListen/ExtractionModels.swift \
		ios/PrivateListen/PrivateListen/ExtractSchemaMap.swift \
		ios/PrivateListen/PrivateListen/MockExtractor.swift \
		ios/PrivateListen/PrivateListen/ExtractDisplay.swift \
		ios/PrivateListen/PrivateListen/ContinueListening.swift \
		ios/PrivateListen/PrivateListen/PointListening.swift \
		ios/PrivateListen/PrivateListen/PlayerReading.swift \
		ios/PrivateListen/PrivateListen/ListenPicks.swift \
		ios/PrivateListen/PrivateListen/EpisodePresentationPolicy.swift \
		ios/PrivateListen/PrivateListen/ExtractStore.swift \
		ios/PrivateListen/PrivateListen/Episode.swift \
		ios/PrivateListen/PrivateListen/LibrarySnapshot.swift \
		ios/PrivateListen/PrivateListen/LibraryStore.swift \
		ios/PrivateListen/PrivateListen/DiscoverCatalog.swift \
		ios/PrivateListen/PrivateListen/PendingTranscript.swift \
		ios/PrivateListen/PrivateListen/OSSConfig.swift \
		ios/PrivateListen/PrivateListen/OSSLibraryClient.swift \
		ios/PrivateListen/PrivateListen/OSSEpisodePuller.swift \
		ios/PrivateListen/PrivateListen/ArtworkImageValidator.swift \
		ios/PrivateListen/Shared/InboxDrop.swift \
		ios/PrivateListen/PrivateListenTests/PointListenChecks.swift && \
		"$$tmp/checks" fixtures/point-listen/episodes/point-listen-isolated "$$tmp/kin"; \
	fi

# 声间装机 / 宣称可听前必须跑。没有平台/编译器则失败，不能跳过；真机 UI 四连另验。
export SHENGJIAN_REMOTE_TIP
shengjian-before-claim-ready shengjian-require-remote-tip: override SHENGJIAN_REMOTE_TIP := $(or $(value TIP),$(value SHA))
shengjian-before-claim-ready: test-scroll-regress
	@bash attention/shengjian-pre-claim-ready.sh
	@SHENGJIAN_REQUIRE_SWIFTC=1 $(MAKE) test-library-snapshot test-continue-ux test-extract-display test-point-listen test-player-listen-note-ui test-books
	@echo "声间：装机/宣称可听前检查通过（继续播放旅程 + 听后感 + mock 不冒充 ready）。"

shengjian-source-gate:
	@bash attention/shengjian-pre-claim-ready.sh --source-only

shengjian-require-remote-tip:
	@$(PYTHON) scripts/shengjian_remote_tip.py -- "$$SHENGJIAN_REMOTE_TIP"

# Isolated, no-provider book tests; native IO runs only against a self-authored draft package.
test-books:
	@$(PYTHON) tests/test_book_integration.py
	@$(PYTHON) tests/test_book_preinstall.py
	@if [ "$$(uname -s)" != Darwin ] || ! command -v swiftc >/dev/null 2>&1; then \
		if [ "$${SHENGJIAN_REQUIRE_SWIFTC:-}" = 1 ]; then echo "book native probes require macOS + swiftc" >&2; exit 1; fi; \
		echo "skip book native probes (requires macOS + swiftc)"; \
	else \
		tmp=$$(mktemp -d "$${TMPDIR:-/tmp}/shengjian-book-probe.XXXXXX") && \
		package=$$(PYTHONPATH=scripts $(PYTHON) tests/book_import_fixture.py "$$tmp") && \
		swiftc -parse-as-library ios/PrivateListen/PrivateListen/BookProgress.swift ios/PrivateListen/PrivateListenTests/BookProgressProbe.swift -o "$$tmp/progress" && "$$tmp/progress" && \
		swiftc -parse-as-library ios/PrivateListen/PrivateListen/BookProgress.swift ios/PrivateListen/PrivateListen/BookStore.swift ios/PrivateListen/PrivateListenTests/BookImportProbe.swift -o "$$tmp/import" && "$$tmp/import" "$$package" "$$tmp/documents"; \
	fi

# Explicit authorized real-package input; all IO remains inside a fresh temporary probe directory.
.PHONY: test-book-preinstall
test-book-preinstall:
	@test -n "$(BOOK_JOURNEY_PACKAGE)" && test -n "$(BOOK_JOURNEY_DRAFT)" || (echo "Set authorized BOOK_JOURNEY_PACKAGE and BOOK_JOURNEY_DRAFT; no provider is called"; exit 1)
	@tmp=$$(mktemp -d "$${TMPDIR:-/tmp}/shengjian-preinstall.XXXXXX") && \
	swiftc -parse-as-library ios/PrivateListen/PrivateListen/BookProgress.swift ios/PrivateListen/PrivateListen/BookStore.swift ios/PrivateListen/PrivateListenTests/BookPreinstallJourneys.swift -o "$$tmp/journeys" && \
	"$$tmp/journeys" "$(BOOK_JOURNEY_PACKAGE)" "$(BOOK_JOURNEY_DRAFT)" "$$tmp/data"


# 声间官方 iphoneos 签包入口。必须走门禁：干净工作区 + 安全分支远端 tip。
# 不更新 dist/CURRENT。OUTPUT 必须是隔离目录。
test-scroll-regress:
	@$(PYTHON) scripts/shengjian_scroll_gate.py --cwd .

shengjian-build-gate:
	@$(PYTHON) scripts/shengjian_build_gate.py --cwd . $(if $(BRANCH),--branch $(BRANCH),)

shengjian-sign-iphoneos:
	@test -n "$(OUTPUT)" || (echo "Set OUTPUT to an isolated directory; this entry never writes CURRENT" >&2; exit 2)
	@$(PYTHON) scripts/shengjian_sign_iphoneos.py --output "$(OUTPUT)" --cwd . $(if $(BRANCH),--branch $(BRANCH),) $(if $(EXPECTED_SHA),--expected-sha $(EXPECTED_SHA),)

test-shengjian-build-audio:
	@$(PYTHON) -m unittest tests.test_shengjian_build_gate tests.test_shengjian_scroll_gate tests.test_shengjian_sign_iphoneos tests.test_shengjian_library_snapshot tests.test_shengjian_audio_preflight tests.test_shengjian_publish_hooks
