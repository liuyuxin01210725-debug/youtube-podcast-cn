import unittest
from pathlib import Path


APP = Path(__file__).resolve().parents[1] / "ios/PrivateListen/PrivateListen"
LIBRARY = (APP / "LibraryView.swift").read_text(encoding="utf-8")


class LibrarySearchLayoutTests(unittest.TestCase):
    def test_inline_search_sits_above_the_list_and_focuses_after_mount(self):
        header = LIBRARY[LIBRARY.index("                    topHeader"):LIBRARY.index("                    contentBody")]
        self.assertIn("if searchPresented {", header)
        self.assertIn("inlineSearchBar", header)
        self.assertEqual(LIBRARY.count('accessibilityIdentifier("library.search.field")'), 1)
        self.assertIn(".focused($searchFieldFocused)", LIBRARY)
        self.assertIn("guard pendingSearchFocus else { return }", LIBRARY)
        self.assertIn("pendingSearchFocus = false\n                        searchFieldFocused = true", LIBRARY)
        self.assertNotIn(".onAppear { searchFieldFocused = true }", LIBRARY)
        self.assertIn(".onSubmit { searchFieldFocused = false }", LIBRARY)

    def test_toolbar_search_is_available_at_any_library_size(self):
        header = LIBRARY[LIBRARY.index("private var topHeader:"):LIBRARY.index("private var inlineSearchBar:")]
        self.assertNotIn("library.episodes", header)
        self.assertIn("pendingSearchFocus = true", header)
        self.assertIn("searchPresented = true", header)
        self.assertIn('accessibilityIdentifier("library.search")', header)

    def test_search_presentation_removes_mini_player_from_bottom_inset(self):
        self.assertIn(".safeAreaInset(edge: .bottom, spacing: 0) {\n                bottomControls", LIBRARY)
        controls = LIBRARY[LIBRARY.index("private var bottomControls:"):LIBRARY.index("private var topHeader:")]
        self.assertIn("if shouldShowFloatingMiniBar, let episode = miniEpisode {", controls)
        self.assertIn("MiniPlayerBar(", controls)
        self.assertIn("guard !searchPresented, !player.fullPlayerOpen, miniEpisode != nil", LIBRARY)
        self.assertNotIn("shouldShowFloatingMiniBar ? 84", LIBRARY)
        self.assertNotIn(".frame(height: 84)", LIBRARY)

    def test_titles_and_small_artwork_do_not_repeat_internal_labels(self):
        self.assertIn("title: episode.listenerTitle", LIBRARY)
        theme = (APP / "WarmPaperTheme.swift").read_text()
        self.assertIn("Text(labels.initial)", theme)
        self.assertNotIn("Text(labels.subLabel)", theme)
        player = (APP / "PlayerView.swift").read_text()
        self.assertIn('Text(production.map', player)
        self.assertIn('制作编号', player)
        self.assertIn('confirmationMessage(episodeTitle: episode.listenerTitle)', player)

    def test_timed_rows_keep_search_follow_and_body_on_the_same_anchor(self):
        player = (APP / "PlayerView.swift").read_text()
        self.assertIn("let nodes = reading.standaloneNodes", player)
        self.assertNotIn("ForEach(reading.nodes)", player)
        self.assertIn("paragraphByNodeID: reading.paragraphByNodeID", player)
        self.assertIn("reading?.captionAnchor(for: targetID)", player)
        self.assertIn("scroll.scrollTo(anchor, anchor: .center)", player)
        self.assertIn(".onChange(of: activeCaptionID)", player)
        self.assertIn("captionVisibility.nodeAppeared(anchor, generation: generation)", player)
        self.assertIn("captionVisibility.nodeDisappeared(anchor, generation: generation)", player)
        self.assertEqual(player.count("WarmPaperTimedRow(seconds:"), 3)
        self.assertNotIn(".padding(.horizontal, isActive ?", player)

    def test_small_transport_buttons_have_a_full_target(self):
        theme = (APP / "WarmPaperTheme.swift").read_text()
        self.assertIn("frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())", theme)
        for name in ["MiniPlayerBar.swift", "EpisodePlayerChromeView.swift"]:
            view = (APP / name).read_text()
            button = view[view.index(".frame(width: 34, height: 34)"):]
            self.assertIn(".warmPaperControlTarget()", button[:button.index(".buttonStyle(.plain)")])
        self.assertNotIn(".padding(.vertical, -7)", LIBRARY)

    def test_review_fixes_layout_and_player_topbar_wiring(self):
        player = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        # Item 2: no flashing bare ellipsis button in captionToolbar
        toolbar = player[player.index("private var captionToolbar:"):player.index("private func searchResultsSection(")]
        self.assertNotIn("player.sentence.more.", toolbar)
        self.assertNotIn("Image(systemName: \"ellipsis\")", toolbar)
        self.assertIn(".onChange(of: activeCaption.activeID, initial: true)", player)
        self.assertIn("captionVisibility.updateActiveID(id)", player)
        self.assertIn("let generation = captionVisibility.mediaGeneration", player)
        self.assertIn("timeLabel: reading.formattedStart(at: index)", player)
        self.assertIn("reading.activeCaptionAnchor(", player)
        self.assertNotIn("private var activeNodeID:", player)
        # Item 10: EpisodeSeekFeedbackBar close button uses >= 44pt target
        feedback = player[player.index("private struct EpisodeSeekFeedbackBar:"):player.index("// MARK: - 导读页")]
        self.assertIn(".warmPaperControlTarget()", feedback)
        self.assertNotIn(".frame(width: 26, height: 28)", feedback)
        # Item 5 & 7: filterBar hairline + source section spacing 16pt/30pt
        fbar = LIBRARY[LIBRARY.index("private var filterBar:"):LIBRARY.index("private func filterMenuButton(")]
        self.assertIn("WarmPaperColor.lineHairline", fbar)
        self.assertIn(".frame(height: 0.5)", fbar)
        self.assertIn(".padding(.top, 16)", LIBRARY)
        # Item 8: LibraryView does not auto-clear PlayerView's star banner
        self.assertIn("guard path.isEmpty else { return }", LIBRARY)


if __name__ == "__main__":
    unittest.main()
